//! Compile-Time Exhaustive Test Generation
//!
//! Enumerates every execution path through a handler function and generates
//! a declarative test case (JSONL) for each one. Paths are finite because
//! zttp's JS subset has no back-edges (while/do-while banned) and no
//! exceptions (try/catch banned). The IR tree IS the control flow graph.
//!
//! Each test specifies: the request that triggers the path, virtual module
//! stubs with concrete return values derived from branch conditions, and
//! the expected response status from the return statement.
//!
//! Output format matches the existing declarative test runner (test_runner.zig)
//! so generated tests are immediately runnable via --test.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const object = @import("zts-engine").object;
const atom_table = @import("zts-engine").atom_table;
const builtin_modules = @import("zts-engine").builtin_modules;
const module_facts_mod = @import("module_facts.zig");
const route_resolution = @import("route_resolution.zig");
const effect_inference = @import("effect_inference.zig");
const flow_rules = @import("flow_rules.zig");
const intrinsic_lowering = @import("intrinsic_lowering.zig");
const mb = @import("zts-engine").module_binding;
const type_pool_mod = @import("type_pool.zig");
const type_env_mod = @import("type_env.zig");
const status_check = @import("status_check.zig");
const literal_node = @import("zts-engine").literal_node;
const ok_record_mod = @import("ok_record.zig");
const handler_contract = @import("zts-contracts").handler_contract;
const contract_types = @import("zts-contracts").contract_types;

const Node = ir.Node;
pub const NodeIndex = ir.NodeIndex;
const IrView = ir.IrView;
pub const null_node = ir.null_node;
const packBindingKey = @import("binding_key.zig").packBindingKey;
pub const ResponseStatus = contract_types.ResponseStatus;

// ---------------------------------------------------------------------------
// Path constraints
// ---------------------------------------------------------------------------

pub const Constraint = union(enum) {
    req_method: []const u8,
    /// The request method must differ from this value: the false side of a
    /// `req.method` comparison.
    req_method_not: []const u8,
    req_url: []const u8,
    /// The request URL must differ from this value.
    req_url_not: []const u8,
    stub_truthy: StubInfo,
    stub_falsy: StubInfo,
    result_ok: StubInfo,
    result_not_ok: StubInfo,
    /// A status test on an `ok`-record call that is not the complement of
    /// `ok`. It is not a failure path and no coverage counts it: it only
    /// fixes the status that the call's stub carries on this path.
    status_is: StatusIs,

    /// The call that this constraint tests for failure, for the variants that
    /// fault coverage counts as a call site: a truthiness or `ok` test. Null for
    /// every other variant, including `status_is`, which only fixes the status a
    /// stub carries.
    pub fn countedSite(self: Constraint) ?StubInfo {
        return switch (self) {
            .stub_truthy, .stub_falsy, .result_ok, .result_not_ok => |info| info,
            .req_method, .req_method_not, .req_url, .req_url_not, .status_is => null,
        };
    }

    /// Whether this constraint represents an I/O failure condition.
    pub fn isFailure(self: Constraint) bool {
        return switch (self) {
            .stub_falsy, .result_not_ok => true,
            // exhaustive: only stub_falsy and result_not_ok model an I/O failure; the other variants constrain the request or a success path.
            else => false,
        };
    }
};

pub const StubInfo = struct {
    module: []const u8,
    func: []const u8,
    returns: mb.ReturnKind,
    call_site: NodeIndex = null_node,
};

/// The call's `status` comparison must take the value `expect` on this path.
pub const StatusIs = struct {
    stub: StubInfo,
    comparison: status_check.Comparison,
    expect: bool,
};

// ---------------------------------------------------------------------------
// Generated test
// ---------------------------------------------------------------------------

pub const IoStub = struct {
    seq: u32,
    module: []const u8,
    func: []const u8,
    result_json: []const u8,
    call_site: NodeIndex = null_node,
    /// True when the call is the left operand of `??` and its export returns an
    /// optional. The fallback is the explicit failure path for the absent
    /// value, so fault coverage counts the site as covered.
    absent_handled: bool = false,
    /// Canonical arg signature (pipe-delimited), owned when non-null.
    /// See `handler_contract.PathIoCall.arg_signature` for the format.
    arg_signature: ?[]const u8 = null,
};

pub const GeneratedTest = struct {
    name: []const u8,
    method: []const u8,
    url: []const u8,
    has_auth_header: bool,
    /// The status the path returns. `unknown` when the analysis cannot read it:
    /// the generated test then asserts no status.
    expected_status: ResponseStatus,
    io_stubs: std.ArrayList(IoStub),
    constraints: []const Constraint = &.{},
    /// True when this path begins at a function dispatched by `routerMatch`.
    route_root: bool = false,
    root_function: NodeIndex = null_node,
    /// Where the path ends: the returned value, or the condition of the failed
    /// `assert`. Null when no node ends it.
    exit: NodeIndex = null_node,
    /// The walk took a loop body before it emitted this path. The conditions in
    /// that body are not in `constraints`, and the path set is not exhaustive.
    after_loop: bool = false,
};

fn stubInfoEql(a: StubInfo, b: StubInfo) bool {
    return std.mem.eql(u8, a.module, b.module) and
        std.mem.eql(u8, a.func, b.func) and
        a.returns == b.returns and
        a.call_site == b.call_site;
}

fn constraintEql(a: Constraint, b: Constraint) bool {
    return switch (a) {
        .req_method => |x| b == .req_method and std.mem.eql(u8, x, b.req_method),
        .req_method_not => |x| b == .req_method_not and std.mem.eql(u8, x, b.req_method_not),
        .req_url => |x| b == .req_url and std.mem.eql(u8, x, b.req_url),
        .req_url_not => |x| b == .req_url_not and std.mem.eql(u8, x, b.req_url_not),
        .stub_truthy => |x| b == .stub_truthy and stubInfoEql(x, b.stub_truthy),
        .stub_falsy => |x| b == .stub_falsy and stubInfoEql(x, b.stub_falsy),
        .result_ok => |x| b == .result_ok and stubInfoEql(x, b.result_ok),
        .result_not_ok => |x| b == .result_not_ok and stubInfoEql(x, b.result_not_ok),
        .status_is => |x| b == .status_is and stubInfoEql(x.stub, b.status_is.stub) and
            x.expect == b.status_is.expect and
            x.comparison.op == b.status_is.comparison.op and
            x.comparison.literal_left == b.status_is.comparison.literal_left and
            x.comparison.literal == b.status_is.comparison.literal,
    };
}

/// The contract condition for a constraint, or null for one the contract does
/// not record: a status test that is not a failure path, and a negative request
/// constraint. `PathCondition.Kind` has no negative request kind, and the
/// contract bytes do not gain one.
fn dupePathCondition(
    allocator: std.mem.Allocator,
    constraint: Constraint,
) !?handler_contract.PathCondition {
    return switch (constraint) {
        .status_is, .req_method_not, .req_url_not => null,
        .req_method => |value| .{
            .kind = .req_method,
            .value = try allocator.dupe(u8, value),
        },
        .req_url => |value| .{
            .kind = .req_url,
            .value = try allocator.dupe(u8, value),
        },
        .stub_truthy, .result_ok => |info| try dupeIoCondition(allocator, .io_ok, info),
        .stub_falsy, .result_not_ok => |info| try dupeIoCondition(allocator, .io_fail, info),
    };
}

fn dupeIoCondition(
    allocator: std.mem.Allocator,
    kind: handler_contract.PathCondition.Kind,
    info: StubInfo,
) !handler_contract.PathCondition {
    const module = try allocator.dupe(u8, info.module);
    errdefer allocator.free(module);
    const func = try allocator.dupe(u8, info.func);
    return .{ .kind = kind, .module = module, .func = func };
}

fn dupePathIoCall(
    allocator: std.mem.Allocator,
    stub: IoStub,
) !handler_contract.PathIoCall {
    const module = try allocator.dupe(u8, stub.module);
    errdefer allocator.free(module);
    const func = try allocator.dupe(u8, stub.func);
    errdefer allocator.free(func);
    const arg_signature = if (stub.arg_signature) |signature|
        try allocator.dupe(u8, signature)
    else
        null;
    return .{
        .module = module,
        .func = func,
        .arg_signature = arg_signature,
    };
}

/// The version of the path analysis, hashed into `policyHash`.
///
/// The path generator and the fault-coverage checker that reads its paths
/// decide `fault_covered` and the other path properties. The acceptance kernel
/// takes those on the producer's word, and rule metadata does not move when the
/// analysis learns to prove less or more. Any change to what fault coverage can
/// prove (which calls count as failable, which forks the generator emits, what
/// blocks `fault_covered`, how a site is keyed) MUST bump this number. The bump
/// moves `policy_hash`, so a contract stamped by an older analysis no longer
/// matches the policy and is rebuilt instead of trusted. It lives here, beside
/// the walk that the fault-coverage checker consumes, as `flow_analyzer_version`
/// lives with the flow checker.
///
/// 1 is the implicit version before this constant existed: no path version was
/// hashed. 2 is the analysis after every failable call counts as a site, a call
/// the walk cannot see or a non-exhaustive walk blocks `fault_covered`, and
/// `fetch` is an upstream call forked by `res.ok`. 3 (R4) enumerates the
/// short-circuit cases of an `&&` condition, counts failable calls in imported
/// files and blocks on any import it cannot scan, forks on a `res.status`
/// comparison that is the complement of `ok`, and counts the severities that
/// F5 declared. The code review fixes amend 3 before it ships, so it is not a
/// new version: a failable call that a path condition tests is walked, so it is
/// not listed as unseen; a path that no request or stub can satisfy is not
/// emitted; and a `req.method` or `req.url` comparison constrains its false side
/// (`req_method_not`, `req_url_not`). Version 3 is unpushed, so no released
/// artifact is stamped with the old analysis. A pre-fix version 3 artifact on a
/// developer machine under-claims `fault_covered` against the fixed analysis (the
/// walked-call fix only adds proven cases) and over-lists behaviors (the
/// infeasible-path fix removes paths), so it never claims a property that the
/// fixed analysis refuses.
///
/// 4 changes three things, and each changes which forks the generator emits or
/// which calls it records. The I/O tracker (W6) records a module call in every
/// expression position (a returned value, an initializer, an `if` condition, a
/// `for...of` iterable, a `match` discriminant, an inline callback) in
/// evaluation order, where 3 recorded only a whole initializer or statement
/// value. A string literal argument that holds `|` has the signature `?`
/// (W7a). An `assert c, e` (W8) forks one failure path for each way `c` is
/// false, with the status of `e`, or 500 for a bare `assert`. A returned
/// `match` (T5) forks one path for each arm, with the status of the arm body,
/// where 3 emitted one path with status 200.
///
/// A version 3 artifact probably over-claims against 4 for a handler that uses
/// one of these forms. Its path set lacks the `assert` failure paths and the
/// arm paths of a returned `match`, so the response statuses and the path count
/// it lists are probably incomplete. Its I/O sequence lacks the calls that 3 did
/// not record, so its cost envelope is probably too low. It probably
/// under-claims `fault_covered` for a failable call that an `assert` guards,
/// because 3 had no failure path to hold `result_not_ok`. For a handler with
/// none of these forms the paths are the same under 3 and 4, and only the
/// policy hash differs. This has not been measured over every handler.
///
/// 5 changes what `fault_covered` proves for a handler with no failable I/O
/// site: it holds when the analysis is complete, where 4 required at least one
/// site. The compile path also stamps the property and the fault record for
/// every handler, as the check path does. A version 4 artifact under-claims
/// `fault_covered` for a handler with no failable site, so it never claims a
/// property that 5 refuses.
///
/// 6 changes what a behavior path records as its response status. A status
/// is now `known(n)` or `unknown`. Version 5 recorded 200 for every value that
/// was not an integer literal in an options object: a user helper call, a
/// returned identifier, `hole()`, a route dispatch, a computed or ternary
/// status, a spread, an options identifier, a `Response.rawJson` literal, and
/// every `Response.redirect`. Version 6 reads `rawJson` like `json`, answers 302
/// for `Response.redirect(url)` and the literal of its second argument, answers
/// 500 for an integer literal outside 100 to 599 and for a bare `return;`, and
/// records `unknown` for everything else. The behavior diff treats `unknown` as
/// equal to no known status, and as equal to `unknown` only for the same
/// program. The contract wire writes `"status": null` for `unknown`, and its
/// version is 25.
///
/// A version 5 artifact probably over-claims against 6 for a handler that
/// returns a response through one of those shapes: its record holds 200 where
/// the runtime answers another status, so a behavior diff against it can read
/// `equivalent` where the status changed. A handler whose every return is a
/// `Response` helper call with a literal status has the same paths under 5 and
/// 6, and only the policy hash differs. This has not been measured over every
/// handler.
///
/// Version 6 also changes which module calls a path records. A call by name to
/// a function of the same file (a module-level function, a nested function
/// declaration, a `const` closure, or a function passed by name as an
/// argument) records the module calls of that function's body at the call
/// site; version 5 recorded none. A module call in an `if` branch that does
/// not return stays on the path that took the branch, with the condition as a
/// constraint; version 5 dropped it from every path. An `if` whose
/// then-branch returns and whose else-branch falls through keeps the paths
/// after the `if`; version 5 dropped them. A version 5 artifact
/// probably under-records the I/O sequence of a handler with either shape, so
/// its cost envelope is probably too low and a behavior diff against it can read
/// `equivalent` where a call changed. An imported function, an alias, and a
/// function bound with `let` stay unexpanded.
/// Version 7 enters fluent-match callbacks and follows their return and
/// fallthrough continuations without evaluating the match subject twice.
///
/// 8 ties a name to its initializer only when the name is a `const`. Version 7
/// also tied a `let`, and an assignment did not end the tie. So
/// `let ok = verifyWebhookSignature(...); ok = true;` still counted as a passed
/// check, and `fault_covered` was proven for a handler that accepts a forged
/// signature. A version 7 artifact over-claims `fault_covered` for a handler
/// that tests a reassigned name. The profile refuses a `let` that nothing
/// reassigns (ZTS604), so 8 loses no fact about a name that keeps its value.
/// It also reads the status of a same-file function whose only statement returns
/// a `Response` helper call (`calledFunctionStatus`). Version 7 recorded an
/// unknown status there, so a refusal through `unauthorized()` lost
/// `fault_covered`.
pub const path_analyzer_version: u32 = 8;

/// Methods tried in order for a path whose constraints name no method.
const request_method_candidates = [_][]const u8{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS" };

/// URLs tried in order for a path whose constraints name no URL.
const request_url_candidates = [_][]const u8{
    "/",
    "/__zttp_alternate__",
    "/__zttp_alternate_2__",
    "/__zttp_alternate_3__",
};

// ---------------------------------------------------------------------------
// PathGenerator
// ---------------------------------------------------------------------------

pub const PathGenerator = struct {
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    /// Borrowed through generator cleanup. Unavailable facts make recursion
    /// conservative without starting a private analyzer.
    effect_facts: effect_inference.EffectFactsRef,

    /// Binding tracking: local slot -> module function metadata.
    module_fn_bindings: std.AutoHashMapUnmanaged(u16, FnMeta),
    /// Shared import index, injected by the orchestrator when one exists.
    /// Borrowed; must outlive the generator. Null means build a private one.
    facts: ?*const module_facts_mod.ModuleFacts = null,
    owned_facts: ?module_facts_mod.ModuleFacts = null,
    /// Initializer of each `const`: packed(scope, slot) -> NodeIndex. A `let`
    /// has no entry, because an assignment can replace its initializer.
    var_inits: std.AutoHashMapUnmanaged(u32, NodeIndex),
    /// Request parameter binding key.
    req_binding_key: ?u32,
    /// Slot bound to req.method.
    method_binding_key: ?u32,
    /// Slot bound to req.url or req.path.
    url_binding_key: ?u32,

    /// Per-path bindings of a forked `match` declaration: packed(scope, slot)
    /// -> the body of the arm that this path took. Set only for a `const`
    /// whose every reference is a `return` of the name (`onlyReturned`).
    /// `extractExprStatus` reads it for an identifier.
    bound_arms: std.AutoHashMapUnmanaged(u32, NodeIndex),
    /// The match result that a return from the active fluent callback supplies.
    callback_return: ?*const ReturnTarget,

    /// The same-file functions that a call can name, by binding name atom.
    /// Built once, on the first call that no module export answers
    /// (`namedFunctionBody`). `built_named_fns` guards the build.
    named_fns: std.AutoHashMapUnmanaged(u16, NamedFunction),
    built_named_fns: bool,
    /// The `const` initializers of the module, built by `generate`. The status
    /// rule reads them (`literal_node.zig`).
    literals: ?literal_node.Index = null,
    /// Function bodies under expansion at a call site, innermost last. A body
    /// already on the stack is not expanded again (`expandNamedFunction`).
    expanding: std.ArrayList(NodeIndex),

    /// Accumulated constraints for current path.
    constraints: std.ArrayList(Constraint),
    /// Accumulated I/O call sequence for current path.
    io_seq: std.ArrayList(IoCall),
    /// Active for...of loop bounds for the current path.
    loop_stack: std.ArrayList(LoopFrame),
    /// Owned provenance descriptions from popped loop frames. I/O and path
    /// cost snapshots borrow these strings until PathGenerator.deinit.
    retired_loop_descs: std.ArrayList([]const u8),
    /// Per-emitted-path I/O multiplicity snapshots.
    path_costs: std.ArrayList(PathCost),
    /// Completed test cases.
    tests: std.ArrayList(GeneratedTest),
    /// Prefix of `tests` produced by the exported handler root.
    handler_tests_end: usize,
    path_count: u32,
    /// The number of condition cases that the walk entered. See `MAX_WALK_STEPS`.
    walk_steps: u32,
    /// First path-cost snapshot produced by a route root. Null when the source
    /// has no resolved route roots.
    route_costs_start: ?usize,
    walking_route_root: bool,
    walking_root_function: NodeIndex,
    /// Set when a construct was walked as a representative skeleton rather than
    /// enumerated. A loop body is walked once, so the paths through iteration
    /// counts other than one - including zero - are never emitted. Spec gap 11:
    /// a summary must not be presented as exhaustive coverage.
    summarized: bool,
    /// Set when a condition has more than MAX_CONDITION_CASES cases, so some of
    /// its paths were never built.
    cases_truncated: bool,
    /// Set when the handler is recursive or reaches a recursive function. The
    /// generator does not follow calls into user functions at all, so the
    /// recursion is neither enumerated nor costed, and no constant bound over
    /// it is earned. Spec 5.6: no runtime stack cap may be presented as a
    /// termination proof.
    reaches_recursion: bool,
    /// The first function value that sits outside the positions the call graph
    /// covers, in the handler's module or in a sibling module it reaches. A
    /// call through it has no edge, so recursion through it is invisible to
    /// `reaches_recursion`, and no constant bound over the handler is earned.
    /// Kept apart from `reaches_recursion` because `coverage()` reports the
    /// latter as a summarized path set, and an escape does not change the paths.
    function_value_escape: bool,
    /// Where the escape sits in the handler's own module, when it does.
    function_value_escape_site: ?effect_inference.FunctionValueEscape,
    /// Set when the handler's propagated effect row is a lower bound: it calls
    /// through a value this analysis could not resolve, so the module calls it
    /// reaches are missing from the cost count.
    handler_lower_bound: bool,
    /// Set when a `routerMatch` route table or dispatched handler cannot be
    /// resolved to a closed set of functions. Paths and cost facts are then
    /// incomplete, so consumers must not treat the emitted set as exhaustive.
    unresolved_route_dispatch: bool,
    /// Number of calls through a handler value returned by `routerMatch`.
    route_dispatch_count: u32,
    /// Set when the handler does not return one routed response directly.
    route_composition_unmodeled: bool,
    /// Calls to exports with a failure severity that no emitted path holds as
    /// an I/O stub and that no `??` answers. Fault coverage can neither count
    /// nor cover these, so it must not claim the handler is covered. Computed
    /// at the end of `generate`.
    unseen_failable_calls: std.ArrayList(UnseenCall),
    /// What the caller learned about the files the handler imports, one entry
    /// per import record. Borrowed; must outlive the generator. Null means the
    /// caller gave no answer at all (no filesystem, or it did not look), so no
    /// non-builtin import record has an entry and each counts as unseen.
    imported_scan: ?[]const ImportScanEntry = null,

    pub const MAX_PATHS = 1024;
    /// The most condition cases that the walk enters. MAX_PATHS counts emitted
    /// paths, and a handler with no final `return` emits none.
    const MAX_WALK_STEPS = 1 << 17;
    /// The most cases that one condition contributes. A larger condition makes
    /// the path set not exhaustive.
    const MAX_CONDITION_CASES = 256;

    /// Why an import record of the handler has no clean answer.
    pub const BlockReason = enum {
        /// The caller gave no entry for this record.
        not_scanned,
        /// A specifier that is neither `./` nor `../`, such as a bare package.
        not_relative,
        /// A file on the chain could not be resolved, read, stripped, or parsed.
        unreadable,
        /// The import chain went past the depth limit.
        too_deep,
        /// A partner module. Partner exports have no failure model.
        partner,

        pub fn text(self: BlockReason) []const u8 {
            return switch (self) {
                .not_scanned => "not scanned",
                .not_relative => "not a relative path",
                .unreadable => "unreadable",
                .too_deep => "import chain too deep",
                .partner => "partner module",
            };
        }
    };

    /// The answer for one import record of the handler.
    pub const ImportScan = union(enum) {
        /// Every file reachable from the import was scanned and holds no
        /// call or value use of the scanned kind.
        clean,
        /// A file reachable from the import holds a call that the scan lists.
        /// `file` names that file, as the handler reaches it.
        found: struct {
            file: []const u8,
            module: []const u8,
            func: []const u8,
        },
        /// The scan could not reach a verdict. `file` names where it stopped.
        blocked: struct {
            file: []const u8,
            reason: BlockReason,
        },
    };

    /// The scan answer for the import record bound to local slot `slot`.
    pub const ImportScanEntry = struct {
        slot: u16,
        scan: ImportScan,
    };

    /// Where a listed call sits when it is not in the handler file.
    pub const ImportedCause = struct {
        /// The sibling file, or the import specifier when no file was reached.
        file: []const u8,
        /// Null when `file` holds the call (`UnseenCall.module` and `func`
        /// name it). Set when the scan could not reach a verdict.
        blocked: ?BlockReason,
    };

    /// A call of the scanned kind that the walk never recorded on a path.
    pub const UnseenCall = struct {
        /// The call node in the handler file. For an imported file, the
        /// `import_decl` node in the handler that binds the record.
        node: NodeIndex,
        module: []const u8,
        func: []const u8,
        /// Null for a call in the handler file.
        imported: ?ImportedCause = null,
        /// The node is no call: it can change the request (`mayWriteRequest`).
        request_write: bool = false,

        /// The text that names this call in a report. Static for a call in
        /// the handler file; allocated for an imported file. The caller frees
        /// the result when `owned` is true.
        pub fn describe(self: UnseenCall, allocator: std.mem.Allocator) error{OutOfMemory}!struct { text: []const u8, owned: bool } {
            const cause = self.imported orelse return .{ .text = self.func, .owned = false };
            const text = if (cause.blocked) |reason|
                try allocator.print("{s} ({s})", .{ cause.file, reason.text() })
            else
                try allocator.print("{s} in {s}", .{ self.func, cause.file });
            return .{ .text = text, .owned = true };
        }
    };

    /// What the generator keeps of a builtin export.
    pub const FnMeta = struct {
        module: []const u8,
        func: []const u8,
        returns: mb.ReturnKind,
        severity: mb.FailureSeverity,
        /// The export is failable, does not return a `Result`, and its parsed
        /// return type is a record with a top-level `ok: boolean` field (the
        /// `fetch` response), so `x.ok` on a binding initialized from a call forks
        /// success and failure. A `Result` export forks through `returns` alone.
        ok_record: bool = false,
        /// See `CallKind.guarded`.
        guarded: bool,
        /// The arguments of a verifier, when the export is one.
        verifies: ?mb.Verifier = null,
    };

    /// Which calls a scan of the whole IR lists.
    pub const CallKind = enum {
        /// A call that can fail. Fault coverage counts these.
        failable,
        /// A write that a caller may not cause before a check passed
        /// (`FunctionBinding.before_authentication`). A node that can change
        /// the request counts too: a verifier reads the request.
        guarded,

        fn lists(kind: CallKind, meta: FnMeta) bool {
            return switch (kind) {
                .failable => meta.severity != .none,
                .guarded => meta.guarded,
            };
        }
    };

    const IoCall = struct {
        module: []const u8,
        func: []const u8,
        returns: mb.ReturnKind,
        ok_record: bool = false,
        binding_key: ?u32,
        mult: Mult,
        /// IR node of the originating call expression. Used at emission
        /// time to compute an argument signature for the behavior-path
        /// canonicalizer. null when the call was tracked through a wrapper
        /// (e.g. nullish-coalesce) and the original node is unavailable.
        call_node: ?NodeIndex,
        /// The call is the left operand of `??` and returns an optional, so
        /// the fallback answers its absent value.
        absent_handled: bool = false,
    };

    const LoopFrame = struct {
        bound: LoopBound,
    };

    /// The trip-count bound resolved for one `for...of` iterable.
    pub const LoopBound = union(enum) {
        /// Trip count statically known.
        constant: u32,
        /// Trip count = |source|. desc is owned by PathGenerator.
        symbolic: contract_types.BoundProvenance,
        /// Iterable not identifiable at all. desc is owned by PathGenerator.
        unknown: contract_types.BoundProvenance,
    };

    const SourceMult = struct {
        coefficient: u32,
        source: contract_types.BoundProvenance,
    };

    const Mult = union(enum) {
        once,
        constant_x: u32,
        per_source: SourceMult,
        unbounded: contract_types.BoundProvenance,
    };

    const PathCostEntry = struct {
        module: []const u8,
        mult: Mult,
    };

    const PathCost = struct {
        entries: std.ArrayList(PathCostEntry) = .empty,

        fn deinit(self: *PathCost, allocator: std.mem.Allocator) void {
            self.entries.deinit(allocator);
        }
    };

    const ModuleCost = struct {
        module: []const u8,
        bound: contract_types.Bound,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*atom_table.AtomTable,
        effect_facts: effect_inference.EffectFactsRef,
    ) PathGenerator {
        return .{
            .allocator = allocator,
            .ir_view = ir_view,
            .atoms = atoms,
            .effect_facts = effect_facts,
            .module_fn_bindings = .empty,
            .var_inits = .empty,
            .bound_arms = .empty,
            .callback_return = null,
            .named_fns = .empty,
            .built_named_fns = false,
            .expanding = .empty,
            .req_binding_key = null,
            .method_binding_key = null,
            .url_binding_key = null,
            .constraints = .empty,
            .io_seq = .empty,
            .loop_stack = .empty,
            .retired_loop_descs = .empty,
            .path_costs = .empty,
            .tests = .empty,
            .handler_tests_end = 0,
            .path_count = 0,
            .walk_steps = 0,
            .route_costs_start = null,
            .walking_route_root = false,
            .walking_root_function = null_node,
            .summarized = false,
            .cases_truncated = false,
            .reaches_recursion = false,
            .function_value_escape = false,
            .function_value_escape_site = null,
            .handler_lower_bound = false,
            .unresolved_route_dispatch = false,
            .route_dispatch_count = 0,
            .route_composition_unmodeled = false,
            .unseen_failable_calls = .empty,
        };
    }

    pub fn deinit(self: *PathGenerator) void {
        if (self.owned_facts) |*owned| owned.deinit();
        self.module_fn_bindings.deinit(self.allocator);
        self.var_inits.deinit(self.allocator);
        self.bound_arms.deinit(self.allocator);
        self.named_fns.deinit(self.allocator);
        if (self.literals) |*index| index.deinit(self.allocator);
        self.expanding.deinit(self.allocator);
        self.constraints.deinit(self.allocator);
        self.io_seq.deinit(self.allocator);
        for (self.loop_stack.items) |*frame| {
            self.freeLoopBound(frame.bound);
        }
        self.loop_stack.deinit(self.allocator);
        for (self.retired_loop_descs.items) |desc| {
            self.allocator.free(desc);
        }
        self.retired_loop_descs.deinit(self.allocator);
        for (self.path_costs.items) |*cost| {
            cost.deinit(self.allocator);
        }
        self.path_costs.deinit(self.allocator);
        for (self.tests.items) |*t| {
            self.allocator.free(t.name);
            for (t.io_stubs.items) |*stub| {
                if (stub.arg_signature) |sig| self.allocator.free(sig);
            }
            t.io_stubs.deinit(self.allocator);
            if (t.constraints.len > 0) self.allocator.free(t.constraints);
        }
        self.tests.deinit(self.allocator);
        self.unseen_failable_calls.deinit(self.allocator);
    }

    /// Generate test cases for the given handler function.
    pub fn generate(self: *PathGenerator, handler_func: NodeIndex) !void {
        if (self.literals == null) self.literals = try literal_node.Index.build(self.allocator, self.ir_view);
        try self.scanImports();
        const facts = try self.resolveFacts();
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, facts);
        var route_roots = try resolver.routeRoots(self.allocator);
        defer route_roots.deinit(self.allocator);
        self.unresolved_route_dispatch = route_roots.unresolved;
        try self.scanRouteDispatches(&resolver);

        try self.generateRoot(handler_func, false);
        self.handler_tests_end = self.tests.items.len;
        if (self.route_dispatch_count > 1 or
            (self.route_dispatch_count > 0 and self.summarized))
        {
            self.route_composition_unmodeled = true;
        }
        if (route_roots.functions.items.len > 0 and self.route_dispatch_count > 0) {
            self.route_costs_start = self.path_costs.items.len;
        }
        for (route_roots.functions.items) |route_function| {
            if (route_function == handler_func) continue;
            try self.generateRoot(route_function, true);
        }
        self.unseen_failable_calls.clearRetainingCapacity();
        try self.scanUnseenCalls(.failable, self.imported_scan, &self.unseen_failable_calls);
    }

    /// The guarded calls that no emitted path holds as an I/O stub, and each
    /// import whose files hold one or have no answer in `imported`. Call it
    /// after `generate`.
    pub fn unseenGuardedCalls(
        self: *PathGenerator,
        imported: ?[]const ImportScanEntry,
        out: *std.ArrayList(UnseenCall),
    ) error{ OutOfMemory, InvalidIR }!void {
        try self.scanUnseenCalls(.guarded, imported, out);
    }

    /// Find every call of `kind` that no emitted path holds as an I/O stub. The
    /// walk records a call only when it is the initializer of a `const`, or a
    /// bare statement, on a path that reaches a `return`. A call in a nested
    /// function, a helper, an expression, an argument, a `match` scrutinee, or
    /// a branch that does not return is never recorded, so
    /// fault coverage would neither count nor cover it. This scan reads the
    /// whole IR, so it does not depend on what the walk saw, and it names each
    /// call the walk missed. A call that is the left operand of `??` on an
    /// optional-returning export is answered by its fallback and is not listed.
    ///
    /// A call that a path constraint tests is walked even when no path holds it
    /// as an I/O stub: `if (!verifyWebhookSignature(b, s, sig)) return 401` has
    /// the call as its condition, and `walkPaths` only tracks a call that is a
    /// `const` initializer or a bare statement. The fault-coverage checker
    /// counts and covers that site from its constraints, so the scan must not
    /// list it. `Constraint.countedSite` is the set the checker counts. A
    /// guarded call needs the I/O stub itself, because `authenticated` reads
    /// the stubs of each path.
    fn scanUnseenCalls(
        self: *PathGenerator,
        kind: CallKind,
        imported: ?[]const ImportScanEntry,
        out: *std.ArrayList(UnseenCall),
    ) error{ OutOfMemory, InvalidIR }!void {
        var seen: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        defer seen.deinit(self.allocator);
        for (self.tests.items) |test_case| {
            for (test_case.io_stubs.items) |stub| {
                if (stub.call_site == null_node) continue;
                try seen.put(self.allocator, stub.call_site, {});
            }
            if (kind == .failable) for (test_case.constraints) |constraint| {
                const info = constraint.countedSite() orelse continue;
                if (info.call_site == null_node) continue;
                try seen.put(self.allocator, info.call_site, {});
            };
        }

        try scanFileCalls(self.allocator, self.ir_view, self.atoms, &self.module_fn_bindings, kind, &seen, out);
        try self.scanImportRecords(imported, out);
    }

    /// Whether the call at `node` is one that `CallKind.guarded` lists.
    pub fn isGuardedCall(self: *const PathGenerator, node: NodeIndex) bool {
        const call = self.ir_view.getCall(node) orelse return false;
        return (self.getCalleeMeta(call.callee) orelse return false).guarded;
    }

    /// The scan core for one parsed file. It lists every call of `kind` to a
    /// builtin export, and every value use of one, that is not in `walked`.
    /// `walked` holds the call nodes a path recorded as I/O stubs. The
    /// handler file passes it. An imported file has no walk, so it passes
    /// null and every call of `kind` counts. A failable call that is the left
    /// operand of `??` on an optional-returning export is answered by its
    /// fallback and is not listed.
    fn scanFileCalls(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*atom_table.AtomTable,
        bindings: *const std.AutoHashMapUnmanaged(u16, FnMeta),
        kind: CallKind,
        walked: ?*const std.AutoHashMapUnmanaged(NodeIndex, void),
        out: *std.ArrayList(UnseenCall),
    ) error{ OutOfMemory, InvalidIR }!void {
        var absent_answered: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        defer absent_answered.deinit(allocator);
        for (0..ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            if (ir_view.getTag(idx) != .binary_op) continue;
            const bin = ir_view.getBinary(idx) orelse return error.InvalidIR;
            if (bin.op == .nullish) try absent_answered.put(allocator, bin.left, {});
        }

        var callees: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        defer callees.deinit(allocator);

        for (0..ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            const tag = ir_view.getTag(idx) orelse continue;
            if (tag != .call) continue;
            const call = ir_view.getCall(idx) orelse return error.InvalidIR;
            try callees.put(allocator, call.callee, {});
            const meta = calleeMeta(ir_view, bindings, call.callee) orelse continue;
            if (!kind.lists(meta)) continue;
            if (walked) |w| if (w.contains(idx)) continue;
            if (kind == .failable and isOptionalReturn(meta.returns) and absent_answered.contains(idx)) continue;
            try out.append(allocator, .{
                .node = idx,
                .module = meta.module,
                .func = meta.func,
            });
        }

        // An import used as a value can later be called through an
        // alias. The walk cannot resolve that callee to the module, so no path
        // records it. Imports are globals, so a local or parameter never matches.
        for (0..ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            if (ir_view.getTag(idx) != .identifier) continue;
            if (callees.contains(idx)) continue;
            const binding = ir_view.getBinding(idx) orelse continue;
            if (binding.kind != .global) continue;
            const meta = bindings.get(binding.slot) orelse continue;
            if (!kind.lists(meta)) continue;
            try out.append(allocator, .{
                .node = idx,
                .module = meta.module,
                .func = meta.func,
            });
        }

        if (kind == .guarded) for (0..ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            if (!mayWriteRequest(ir_view, atoms, idx)) continue;
            try out.append(allocator, .{ .node = idx, .module = "", .func = "", .request_write = true });
        };
    }

    /// Whether `node` can change the request that a verifier reads. The object
    /// of a write can be an alias of the request or of its headers, so every write
    /// to a property or an element counts. The names of the `Headers` methods that
    /// write count wherever they are read.
    fn mayWriteRequest(ir_view: IrView, atoms: ?*atom_table.AtomTable, node: NodeIndex) bool {
        switch (ir_view.getTag(node) orelse return false) {
            .member_access, .optional_chain => {
                const member = ir_view.getMember(node) orelse return true;
                const name = module_facts_mod.resolveAtomName(ir_view, atoms, member.property) orelse return true;
                const row = flow_rules.findRow(&flow_rules.runtime_prototype_rows, "Headers.prototype", name) orelse return false;
                return row.rule == .header_write or row.rule == .header_delete;
            },
            .assignment => {
                const target = (ir_view.getAssignment(node) orelse return true).target;
                return ir_view.getTag(target) != .identifier;
            },
            // exhaustive: only an assignment and a `Headers` method change a request.
            else => return false,
        }
    }

    /// Every call of `kind`, and every value use of its export, in a file other than
    /// the handler's. `imports` is that file's own import index. The nodes
    /// belong to `ir_view`, so the caller reads each location before it
    /// releases the parse. There is no walk for such a file, so every
    /// call counts.
    pub fn scanImportedFile(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*atom_table.AtomTable,
        imports: []const module_facts_mod.ImportRecord,
        kind: CallKind,
        out: *std.ArrayList(UnseenCall),
    ) error{ OutOfMemory, InvalidIR }!void {
        var bindings: std.AutoHashMapUnmanaged(u16, FnMeta) = .empty;
        defer bindings.deinit(allocator);
        try fillFnBindings(allocator, imports, &bindings);
        try scanFileCalls(allocator, ir_view, atoms, &bindings, kind, null, out);
    }

    /// Count the handler's own imports of files it does not own. A record that
    /// resolves to a builtin module is read by `scanFileCalls`. Every
    /// other record needs a clean answer from the caller (`entries`).
    /// A record with no entry, a blocked entry, an entry with a found call,
    /// and every partner record each add one unseen call, located at the
    /// import. A partner export has no failure model, so no entry can clear it.
    fn scanImportRecords(self: *PathGenerator, entries: ?[]const ImportScanEntry, out: *std.ArrayList(UnseenCall)) error{OutOfMemory}!void {
        const facts = try self.resolveFacts();

        var decl_of: std.AutoHashMapUnmanaged(u16, NodeIndex) = .empty;
        defer decl_of.deinit(self.allocator);
        var decl_scanned = false;

        for (facts.imports.items) |rec| {
            if (rec.resolution == .builtin) continue;

            var call: UnseenCall = .{
                .node = null_node,
                .module = "",
                .func = "",
                .imported = .{ .file = rec.module_specifier, .blocked = .not_scanned },
            };
            if (rec.resolution == .partner) {
                call.imported = .{ .file = rec.module_specifier, .blocked = .partner };
            } else if (importScanFor(entries, rec.slot)) |entry| {
                switch (entry.scan) {
                    .clean => continue,
                    .found => |f| {
                        call.module = f.module;
                        call.func = f.func;
                        call.imported = .{ .file = f.file, .blocked = null };
                    },
                    .blocked => |b| call.imported = .{ .file = b.file, .blocked = b.reason },
                }
            }

            if (!decl_scanned) {
                try self.indexImportDecls(&decl_of);
                decl_scanned = true;
            }
            if (decl_of.get(rec.slot)) |node| call.node = node;
            try out.append(self.allocator, call);
        }
    }

    fn importScanFor(entries: ?[]const ImportScanEntry, slot: u16) ?ImportScanEntry {
        for (entries orelse return null) |entry| {
            if (entry.slot == slot) return entry;
        }
        return null;
    }

    /// Map each imported local slot to the `import_decl` node that binds it.
    fn indexImportDecls(
        self: *const PathGenerator,
        out: *std.AutoHashMapUnmanaged(u16, NodeIndex),
    ) error{OutOfMemory}!void {
        for (0..self.ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            if (self.ir_view.getTag(idx) != .import_decl) continue;
            const decl = self.ir_view.getImportDecl(idx) orelse continue;
            var j: u8 = 0;
            while (j < decl.specifiers_count) : (j += 1) {
                const spec_idx = self.ir_view.getListIndex(decl.specifiers_start, j);
                const spec = self.ir_view.getImportSpec(spec_idx) orelse continue;
                try out.put(self.allocator, spec.local_binding.slot, idx);
            }
        }
    }

    /// Give the generator the answer for the handler's non-builtin import
    /// records. Call it before `generate`. Borrowed; `entries` must outlive the
    /// generator. Null says the caller has no answer.
    pub fn setImportedScan(self: *PathGenerator, entries: ?[]const ImportScanEntry) void {
        self.imported_scan = entries;
    }

    fn isOptionalReturn(returns: mb.ReturnKind) bool {
        return switch (returns) {
            .optional_string, .optional_object, .optional_number => true,
            .boolean,
            .number,
            .string,
            .object,
            .undefined,
            .unknown,
            .result,
            .result_list,
            .result_fn,
            .dict,
            .bytes,
            => false,
        };
    }

    /// The failable calls the walk never recorded. See `scanUnseenCalls`.
    pub fn unseenFailableCalls(self: *const PathGenerator) []const UnseenCall {
        return self.unseen_failable_calls.items;
    }

    /// Whether fault coverage may claim the handler is covered. The coverage
    /// report counts only the calls the walk recorded, so it proves nothing
    /// about a call the walk missed or about a path set that is a summary. This
    /// is false when a failable call is on no path, when the path set is not
    /// exhaustive (a summarized loop, recursion, truncation), and when a
    /// `routerMatch` dispatch is unresolved. Callers combine it with
    /// `FaultCoverageReport.isClean`, which still needs one failable site: a
    /// handler with no site at all proves nothing either.
    pub fn faultAnalysisComplete(self: *const PathGenerator) bool {
        return self.routeDispatchesResolved() and
            self.pathsExhaustive() and
            self.unseen_failable_calls.items.len == 0;
    }

    fn generateRoot(self: *PathGenerator, function: NodeIndex, route_root: bool) !void {
        self.req_binding_key = null;
        self.method_binding_key = null;
        self.url_binding_key = null;
        self.var_inits.clearRetainingCapacity();
        self.bound_arms.clearRetainingCapacity();
        self.constraints.clearRetainingCapacity();
        self.io_seq.clearRetainingCapacity();
        self.walking_route_root = route_root;
        self.walking_root_function = function;

        try self.findHandlerBindings(function);
        try self.detectRecursionReach(function);
        const func = self.ir_view.getFunction(function) orelse return;
        try self.walkPaths(func.body);
    }

    fn scanRouteDispatches(
        self: *PathGenerator,
        resolver: *const route_resolution.Resolver,
    ) !void {
        for (0..self.ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            const tag = self.ir_view.getTag(idx) orelse continue;
            if (tag != .call) continue;
            const call = self.ir_view.getCall(idx) orelse return error.InvalidIR;
            var targets = try resolver.resolveDispatch(self.allocator, call.callee) orelse continue;
            defer targets.deinit(self.allocator);
            self.route_dispatch_count += 1;
            if (targets.unresolved) self.unresolved_route_dispatch = true;
            if (!self.isDirectReturnValue(idx)) self.route_composition_unmodeled = true;
        }
    }

    fn isDirectReturnValue(self: *const PathGenerator, call_node: NodeIndex) bool {
        for (0..self.ir_view.nodeCount()) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            if (self.ir_view.getTag(idx) != .return_stmt) continue;
            const value = self.ir_view.getOptValue(idx) orelse continue;
            if (value == call_node) return true;
        }
        return false;
    }

    /// Record whether the handler reaches recursion, so the cost and coverage
    /// claims below can refuse to over-claim over a call graph this generator
    /// never walks into.
    fn detectRecursionReach(self: *PathGenerator, handler_func: NodeIndex) !void {
        // The facts cover a complete program. Keep the structural guard that
        // made a missing root conservative before the facts were projected.
        _ = self.findProgramRoot() orelse {
            self.reaches_recursion = true;
            return;
        };

        // `reachesRecursion` keys on the body: callers hold the
        // `.function_expr` while the projection records the `.function_decl`.
        // The body is the node both agree on.
        const handler_fn = self.ir_view.getFunction(handler_func) orelse {
            self.reaches_recursion = true;
            return;
        };
        const root_reaches_recursion = switch (self.effect_facts) {
            .complete => |facts| facts.reachesRecursion(handler_fn.body),
            .unavailable => true,
        };
        self.reaches_recursion = self.reaches_recursion or root_reaches_recursion;

        // Two more reasons the call graph above is not the whole story. An
        // escaped function value hides a call from it, and a lower-bound row
        // (a call by name to a closure or a nested function, which no
        // collected function has an edge for) hides a callee from it.
        switch (self.effect_facts) {
            .complete => |facts| {
                if (facts.functionValueEscape()) |site| {
                    self.function_value_escape = true;
                    if (self.function_value_escape_site == null) self.function_value_escape_site = site;
                }
                if (facts.rowOfBody(handler_fn.body)) |row| {
                    if (row.function_value_escape) self.function_value_escape = true;
                    if (row.lower_bound) self.handler_lower_bound = true;
                } else {
                    self.handler_lower_bound = true;
                }
            },
            .unavailable => {},
        }
    }

    fn findProgramRoot(self: *const PathGenerator) ?NodeIndex {
        var idx: NodeIndex = 0;
        while (idx < self.ir_view.nodeCount()) : (idx += 1) {
            const tag = self.ir_view.getTag(idx) orelse continue;
            if (tag == .program) return idx;
        }
        return null;
    }

    pub fn getTests(self: *const PathGenerator) []const GeneratedTest {
        return self.tests.items;
    }

    /// Handler-root paths that can be emitted as runnable requests.
    /// Route-root paths stay available through `getTests` for property checks.
    pub fn getHandlerTests(self: *const PathGenerator) []const GeneratedTest {
        return self.tests.items[0..self.handler_tests_end];
    }

    /// Whether the emitted paths are the complete set. False when enumeration
    /// hit a limit, and false when any construct was summarized rather than
    /// enumerated (spec gap 11). Every consumer that reports path coverage MUST
    /// read this rather than recomputing the `MAX_PATHS` comparison, or half of
    /// them keep over-claiming.
    pub fn pathsExhaustive(self: *const PathGenerator) bool {
        return self.coverage() == .exhaustive;
    }

    /// Whether every `routerMatch` dispatch has a closed function target set
    /// and returns its route result directly. Fault coverage uses this narrower
    /// predicate so unknown or discarded route failures cannot prove clean.
    pub fn routeDispatchesResolved(self: *const PathGenerator) bool {
        return !self.unresolved_route_dispatch and !self.route_composition_unmodeled;
    }

    /// Why the enumerated paths are or are not the complete set. Reported
    /// verbatim, because a single "not exhaustive" bool made every cause read
    /// as whichever one the display happened to name.
    pub const Coverage = enum {
        exhaustive,
        /// Hit `MAX_PATHS`, `MAX_CONDITION_CASES`, or `MAX_WALK_STEPS`; the
        /// paths beyond the limit were never built.
        truncated,
        /// A loop body was walked once as a representative iteration.
        summarized_loop,
        /// The handler reaches recursion, which the walk does not follow.
        recursion,
        /// A dynamic or unstable `routerMatch` dispatch can reach a route body
        /// that the generator did not enumerate.
        unresolved_dispatch,
        /// More than one dispatch, or a dispatch under summarized handler
        /// control flow, cannot be composed from one route-root cost summary.
        unmodeled_dispatch_composition,

        pub fn note(self: Coverage) []const u8 {
            return switch (self) {
                .exhaustive => "exhaustive",
                .truncated => "limit reached",
                .summarized_loop => "summarized: a loop body is walked once, not enumerated",
                .recursion => "summarized: the handler reaches recursion, which is not followed",
                .unresolved_dispatch => "unresolved: routerMatch dispatch can reach an unknown route function",
                .unmodeled_dispatch_composition => "summarized: routerMatch dispatch composition is not modeled",
            };
        }
    };

    fn truncated(self: *const PathGenerator) bool {
        return self.cases_truncated or self.walk_steps >= MAX_WALK_STEPS or self.tests.items.len >= MAX_PATHS;
    }

    /// Whether the walk is at a limit. No further path is emitted then, and
    /// `coverage` reports `truncated`, which every consumer reads as not
    /// exhaustive. Another continuation would cost time exponential in the
    /// number of forks and change no verdict.
    fn walkEnded(self: *const PathGenerator) bool {
        return self.path_count >= MAX_PATHS or self.walk_steps >= MAX_WALK_STEPS;
    }

    pub fn coverage(self: *const PathGenerator) Coverage {
        if (self.truncated()) return .truncated;
        if (self.unresolved_route_dispatch) return .unresolved_dispatch;
        if (self.route_composition_unmodeled) return .unmodeled_dispatch_composition;
        if (self.reaches_recursion) return .recursion;
        if (self.summarized) return .summarized_loop;
        return .exhaustive;
    }

    /// Fold every enumerated path's io_seq multiplicities into a per-module
    /// worst-path CostEnvelope. Caller owns the result.
    pub fn buildCostEnvelope(self: *const PathGenerator, allocator: std.mem.Allocator) !contract_types.CostEnvelope {
        // Truncation and unsupported route dispatch composition make the
        // emitted cost incomplete, so the total below is forced to unbounded.
        // Ordinary loop summarization loses path coverage but not the cost
        // bound: `loopMultiplier` still carries the collection length
        // symbolically.
        const is_truncated = self.truncated();
        var handler_cost = contract_types.CostEnvelope{};
        defer handler_cost.deinit(allocator);
        var route_cost = contract_types.CostEnvelope{};
        defer route_cost.deinit(allocator);

        for (self.path_costs.items, 0..) |path_cost, path_index| {
            var path_entries: std.ArrayList(ModuleCost) = .empty;
            defer path_entries.deinit(allocator);

            var path_total = contract_types.Bound{ .constant = 0 };
            for (path_cost.entries.items) |entry| {
                const call_bound = boundFromMult(entry.mult);
                path_total = contract_types.Bound.addBorrowed(path_total, call_bound);

                if (findModuleCost(path_entries.items, entry.module)) |idx| {
                    path_entries.items[idx].bound =
                        contract_types.Bound.addBorrowed(path_entries.items[idx].bound, call_bound);
                } else {
                    try path_entries.append(allocator, .{
                        .module = entry.module,
                        .bound = call_bound,
                    });
                }
            }

            const group = if (self.route_costs_start) |start|
                (if (path_index >= start) &route_cost else &handler_cost)
            else
                &handler_cost;
            try updateWorstPathCost(allocator, group, path_entries.items, path_total);
        }

        var envelope = if (self.route_costs_start != null)
            try composeSequentialCosts(allocator, &handler_cost, &route_cost)
        else
            try handler_cost.dupeOwned(allocator);
        errdefer envelope.deinit(allocator);

        if (is_truncated or self.unresolved_route_dispatch or self.route_composition_unmodeled) {
            const unbounded_desc = try allocator.dupe(
                u8,
                if (self.cases_truncated)
                    std.fmt.comptimePrint("path enumeration truncated at {d} cases of one condition", .{MAX_CONDITION_CASES})
                else if (self.tests.items.len >= MAX_PATHS)
                    std.fmt.comptimePrint("path enumeration truncated at {d}", .{MAX_PATHS})
                else if (is_truncated)
                    std.fmt.comptimePrint("path enumeration truncated at {d} branch cases", .{MAX_WALK_STEPS})
                else if (self.route_composition_unmodeled)
                    "routerMatch dispatch composition is not modeled"
                else
                    "unresolved routerMatch dispatch",
            );
            envelope.total.deinitOwned(allocator);
            envelope.total = .{ .unbounded = .{
                .line = 0,
                .column = 0,
                .desc = unbounded_desc,
            } };
        } else if (self.reaches_recursion) {
            // The recursion's depth is not proven to decrease, and the
            // generator never walks into the call, so every module call the
            // cycle performs is missing from the count above. A constant bound
            // over that is not a bound. Spec 5.6.
            const recursion_desc = try allocator.dupe(u8, "recursion with no proven decreasing argument");
            envelope.total.deinitOwned(allocator);
            envelope.total = .{ .unbounded = .{
                .line = 0,
                .column = 0,
                .desc = recursion_desc,
            } };
        } else if (self.function_value_escape) {
            // A function value outside the positions the call graph covers
            // can be called with no edge to show it. Spec 5.6, as above.
            const site = self.function_value_escape_site;
            const escape_desc = if (site) |found|
                try allocator.print("{s} at line {d}, column {d} {s}, so a call through it is not followed", .{ found.name, found.line, found.column, found.reason() })
            else
                try allocator.dupe(
                    u8,
                    "a function value escapes in a module the handler uses, so a call through it is not followed",
                );
            envelope.total.deinitOwned(allocator);
            envelope.total = .{ .unbounded = .{
                .line = if (site) |found| found.line else 0,
                .column = if (site) |found| found.column else 0,
                .desc = escape_desc,
            } };
        } else if (self.handler_lower_bound) {
            // The handler calls through a value the analysis could not
            // resolve, so the module calls that callee makes are not counted.
            const lower_bound_desc = try allocator.dupe(
                u8,
                "the handler calls through a value the compiler cannot resolve, so its callee is not costed",
            );
            envelope.total.deinitOwned(allocator);
            envelope.total = .{ .unbounded = .{
                .line = 0,
                .column = 0,
                .desc = lower_bound_desc,
            } };
        }

        std.mem.sort(contract_types.CostEntry, envelope.entries.items, {}, costEntryLessThan);
        return envelope;
    }

    fn updateWorstPathCost(
        allocator: std.mem.Allocator,
        group: *contract_types.CostEnvelope,
        path_entries: []const ModuleCost,
        path_total: contract_types.Bound,
    ) !void {
        for (path_entries) |module_cost| {
            if (findCostEntry(group.entries.items, module_cost.module)) |idx| {
                const candidate = contract_types.Bound.maxBorrowed(group.entries.items[idx].bound, module_cost.bound);
                const owned = try candidate.dupeOwned(allocator);
                group.entries.items[idx].bound.deinitOwned(allocator);
                group.entries.items[idx].bound = owned;
            } else {
                const module = try allocator.dupe(u8, module_cost.module);
                errdefer allocator.free(module);
                var bound = try module_cost.bound.dupeOwned(allocator);
                errdefer bound.deinitOwned(allocator);
                try group.entries.append(allocator, .{ .module = module, .bound = bound });
            }
        }

        const total_candidate = contract_types.Bound.maxBorrowed(group.total, path_total);
        const owned_total = try total_candidate.dupeOwned(allocator);
        group.total.deinitOwned(allocator);
        group.total = owned_total;
    }

    fn composeSequentialCosts(
        allocator: std.mem.Allocator,
        handler_cost: *const contract_types.CostEnvelope,
        route_cost: *const contract_types.CostEnvelope,
    ) !contract_types.CostEnvelope {
        var result = contract_types.CostEnvelope{
            .total = try contract_types.Bound.addBorrowed(handler_cost.total, route_cost.total).dupeOwned(allocator),
        };
        errdefer result.deinit(allocator);

        for (handler_cost.entries.items) |handler_entry| {
            const route_bound = if (route_cost.find(handler_entry.module)) |bound|
                bound.*
            else
                contract_types.Bound{ .constant = 0 };
            const module = try allocator.dupe(u8, handler_entry.module);
            errdefer allocator.free(module);
            var bound = try contract_types.Bound.addBorrowed(handler_entry.bound, route_bound).dupeOwned(allocator);
            errdefer bound.deinitOwned(allocator);
            try result.entries.append(allocator, .{ .module = module, .bound = bound });
        }
        for (route_cost.entries.items) |route_entry| {
            if (handler_cost.find(route_entry.module) != null) continue;
            const module = try allocator.dupe(u8, route_entry.module);
            errdefer allocator.free(module);
            var bound = try route_entry.bound.dupeOwned(allocator);
            errdefer bound.deinitOwned(allocator);
            try result.entries.append(allocator, .{ .module = module, .bound = bound });
        }
        return result;
    }

    fn findModuleCost(items: []const ModuleCost, module: []const u8) ?usize {
        for (items, 0..) |item, idx| {
            if (std.mem.eql(u8, item.module, module)) return idx;
        }
        return null;
    }

    fn findCostEntry(items: []const contract_types.CostEntry, module: []const u8) ?usize {
        for (items, 0..) |item, idx| {
            if (std.mem.eql(u8, item.module, module)) return idx;
        }
        return null;
    }

    fn costEntryLessThan(_: void, a: contract_types.CostEntry, b: contract_types.CostEntry) bool {
        return std.mem.lessThan(u8, a.module, b.module);
    }

    fn boundFromMult(mult: Mult) contract_types.Bound {
        return switch (mult) {
            .once => .{ .constant = 1 },
            .constant_x => |count| .{ .constant = count },
            .per_source => |source| .{ .linear = .{
                .coefficient = source.coefficient,
                .base = 0,
                .source = source.source,
            } },
            .unbounded => |source| .{ .unbounded = source },
        };
    }

    /// Write all generated tests as JSONL to writer.
    pub fn writeJsonl(self: *const PathGenerator, writer: anytype) !void {
        for (self.getHandlerTests()) |test_case| {
            // Test header
            try writer.writeAll("{\"type\":\"test\",\"name\":");
            try handler_contract.writeJsonString(writer, test_case.name);
            try writer.writeAll("}\n");

            try writer.writeAll("{\"type\":\"request\",\"method\":");
            try handler_contract.writeJsonString(writer, test_case.method);
            try writer.writeAll(",\"url\":");
            try handler_contract.writeJsonString(writer, test_case.url);
            if (test_case.has_auth_header) {
                try writer.writeAll(",\"headers\":{\"authorization\":\"Bearer test-token\"},\"body\":null}\n");
            } else {
                try writer.writeAll(",\"headers\":{},\"body\":null}\n");
            }

            // I/O stubs
            for (test_case.io_stubs.items) |stub| {
                try writer.print("{{\"type\":\"io\",\"seq\":{d},\"module\":", .{stub.seq});
                try handler_contract.writeJsonString(writer, stub.module);
                try writer.writeAll(",\"fn\":");
                try handler_contract.writeJsonString(writer, stub.func);
                try writer.print(",\"result\":{s}}}\n", .{stub.result_json});
            }

            // Expected response. An unknown status writes no status key, so the
            // test runner asserts none and counts the test as unchecked.
            switch (test_case.expected_status) {
                .known => |status| try writer.print("{{\"type\":\"expect\",\"status\":{d}}}\n", .{status}),
                .unknown => try writer.writeAll("{\"type\":\"expect\"}\n"),
            }
        }
    }

    /// Convert generated tests into BehaviorPath structs for the contract.
    /// Caller owns the returned list and its contents.
    pub fn toBehaviorPaths(self: *const PathGenerator, allocator: std.mem.Allocator) !std.ArrayList(handler_contract.BehaviorPath) {
        var paths: std.ArrayList(handler_contract.BehaviorPath) = .empty;
        errdefer {
            for (paths.items) |*p| p.deinit(allocator);
            paths.deinit(allocator);
        }

        for (self.getHandlerTests()) |test_case| {
            var conditions: std.ArrayList(handler_contract.PathCondition) = .empty;
            errdefer {
                for (conditions.items) |*c| @constCast(c).deinit(allocator);
                conditions.deinit(allocator);
            }

            var is_failure = false;
            for (test_case.constraints) |constraint| {
                if (constraint.isFailure()) is_failure = true;

                var cond = (try dupePathCondition(allocator, constraint)) orelse continue;
                errdefer cond.deinit(allocator);
                try conditions.append(allocator, cond);
            }

            var io_sequence: std.ArrayList(handler_contract.PathIoCall) = .empty;
            errdefer {
                for (io_sequence.items) |*io| @constCast(io).deinit(allocator);
                io_sequence.deinit(allocator);
            }

            for (test_case.io_stubs.items) |stub| {
                var io_call = try dupePathIoCall(allocator, stub);
                errdefer io_call.deinit(allocator);
                try io_sequence.append(allocator, io_call);
            }

            const route_method = try allocator.dupe(u8, test_case.method);
            errdefer allocator.free(route_method);
            const route_pattern = try allocator.dupe(u8, test_case.url);
            errdefer allocator.free(route_pattern);
            try paths.append(allocator, .{
                .route_method = route_method,
                .route_pattern = route_pattern,
                .conditions = conditions,
                .io_sequence = io_sequence,
                .response_status = test_case.expected_status,
                .io_depth = @intCast(test_case.io_stubs.items.len),
                .is_failure_path = is_failure,
            });
        }

        return paths;
    }

    // -------------------------------------------------------------------
    // Phase 1: Scan imports and handler bindings
    // -------------------------------------------------------------------

    /// Resolve the index to read: injected, or private on first use.
    fn resolveFacts(self: *PathGenerator) error{OutOfMemory}!*const module_facts_mod.ModuleFacts {
        if (self.facts) |f| return f;
        if (self.owned_facts == null) {
            self.owned_facts = module_facts_mod.ModuleFacts.build(
                self.allocator,
                self.ir_view,
                self.atoms,
                null,
            ) catch return error.OutOfMemory;
        }
        return &self.owned_facts.?;
    }

    /// Map local binding slots to builtin module function metadata.
    ///
    /// `.builtin` only, matching `fromSpecifier(module) orelse continue`: that
    /// lookup searches `builtin_modules.all` and never a manifest registry, so
    /// a partner-registered module stays skipped.
    fn scanImports(self: *PathGenerator) error{OutOfMemory}!void {
        const facts = try self.resolveFacts();
        try fillFnBindings(self.allocator, facts.imports.items, &self.module_fn_bindings);
    }

    fn fillFnBindings(
        allocator: std.mem.Allocator,
        imports: []const module_facts_mod.ImportRecord,
        bindings: *std.AutoHashMapUnmanaged(u16, FnMeta),
    ) error{OutOfMemory}!void {
        for (imports) |rec| {
            if (rec.resolution != .builtin) continue;
            const entry = builtin_modules.findExport(rec.module_specifier, rec.imported_name) orelse continue;
            try bindings.put(allocator, rec.slot, .{
                // The binding's short name, not its specifier: that is what the
                // downstream comparisons expect.
                .module = entry.binding.name,
                .func = entry.func.name,
                .returns = entry.func.returns,
                .severity = entry.func.failure_severity,
                .ok_record = try ok_record_mod.isOkRecordExport(allocator, entry.func),
                .guarded = entry.func.effect == .write and !entry.func.before_authentication,
                .verifies = entry.func.verifies,
            });
        }
    }

    fn findHandlerBindings(self: *PathGenerator, handler_func: NodeIndex) error{OutOfMemory}!void {
        const func = self.ir_view.getFunction(handler_func) orelse return;
        if (func.params_count == 0) return;

        // First parameter is the request. The parser wraps a parameter in a
        // `.pattern_element`, so read its binding through `paramBinding`, which
        // accepts both shapes.
        const param_idx = self.ir_view.getListIndex(func.params_start, 0);
        if (self.ir_view.paramBinding(param_idx)) |binding| {
            self.req_binding_key = packBindingKey(binding.scope_id, binding.slot);
        }

        // Scan body for `const method = req.method` and `const url = req.url` patterns
        const body = self.ir_view.getBlock(func.body) orelse return;
        var i: u16 = 0;
        while (i < body.stmts_count) : (i += 1) {
            const stmt_idx = self.ir_view.getListIndex(body.stmts_start, i);
            const stmt_tag = self.ir_view.getTag(stmt_idx) orelse continue;
            if (stmt_tag != .var_decl) continue;

            const vd = self.ir_view.getVarDecl(stmt_idx) orelse continue;
            if (vd.init == null_node or vd.kind != .@"const") continue;

            const key = packBindingKey(vd.binding.scope_id, vd.binding.slot);
            try self.var_inits.put(self.allocator, key, vd.init);

            // Check if init is req.method or req.url/req.path
            if (self.isReqMemberAccess(vd.init, "method")) {
                self.method_binding_key = key;
            } else if (self.isReqMemberAccess(vd.init, "url") or self.isReqMemberAccess(vd.init, "path")) {
                self.url_binding_key = key;
            }
        }
    }

    // -------------------------------------------------------------------
    // Phase 2: Path enumeration via recursive IR walk
    // -------------------------------------------------------------------

    fn walkPaths(self: *PathGenerator, node: NodeIndex) error{OutOfMemory}!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;

        switch (tag) {
            .return_stmt => {
                // Leaf: complete path found. The returned value runs before the
                // function returns, so its module calls belong to this path.
                // They are dropped again after the emit: the path ends here.
                const saved_io = self.io_seq.items.len;
                if (self.ir_view.getOptValue(node)) |value| {
                    try self.walkReturnedValue(value);
                } else if (self.callback_return != null) {
                    try self.finishCallbackReturn(null);
                } else {
                    // A bare `return;` hands the runtime a value that is not a
                    // `Response`, and the runtime answers 500, as for a bare
                    // `assert`.
                    try self.emitTestCase(.{ .known = 500 }, node);
                }
                self.io_seq.shrinkRetainingCapacity(saved_io);
            },

            .block, .program => {
                const block = self.ir_view.getBlock(node) orelse return;
                try self.walkBlock(block);
            },

            .if_stmt => {
                const if_s = self.ir_view.getIfStmt(node) orelse return;

                // The condition runs before the fork, so its module calls
                // belong to both paths and to the statements after the `if`.
                try self.trackModuleCall(if_s.condition, null);

                const saved_constraints = self.constraints.items.len;
                const saved_io = self.io_seq.items.len;

                // Each branch is walked once for each way the condition takes
                // its value.
                var sides = try self.conditionSides(if_s.condition);
                defer sides.deinit(self.allocator);
                for ([_]NodeIndex{ if_s.then_branch, if_s.else_branch }, [_]*const ConditionCases{ &sides.when_true, &sides.when_false }) |branch, cases| {
                    if (branch == null_node) continue;
                    for (0..cases.count()) |k| {
                        if (!try self.enterCase(cases, k)) continue;
                        try self.walkPaths(branch);
                        self.constraints.shrinkRetainingCapacity(saved_constraints);
                        self.io_seq.shrinkRetainingCapacity(saved_io);
                    }
                }
                // If no else and then-branch doesn't always return, fall-through
                // is handled by the caller walking the next statement in the block.
            },

            .match_expr => {
                const match_data = self.ir_view.getMatchExpr(node) orelse return;
                // The discriminant runs once, before any arm.
                try self.trackModuleCall(match_data.discriminant, null);
                var i: u8 = 0;
                while (i < match_data.arms_count) : (i += 1) {
                    const arm_idx = self.ir_view.getListIndex(match_data.arms_start, i);
                    const arm = self.ir_view.getMatchArm(arm_idx) orelse continue;
                    const saved = self.constraints.items.len;
                    const saved_io = self.io_seq.items.len;
                    if (arm.kind == .callback) {
                        try self.trackInlineFunctionBody(arm.body);
                    } else {
                        try self.walkPaths(arm.body);
                    }
                    self.constraints.shrinkRetainingCapacity(saved);
                    self.io_seq.shrinkRetainingCapacity(saved_io);
                }
            },

            .var_decl => {
                const vd = self.ir_view.getVarDecl(node) orelse return;
                if (vd.init != null_node) {
                    const key = packBindingKey(vd.binding.scope_id, vd.binding.slot);
                    if (vd.kind == .@"const") try self.var_inits.put(self.allocator, key, vd.init);
                    try self.trackModuleCall(vd.init, key);
                }
            },

            .expr_stmt => {
                if (self.ir_view.getOptValue(node)) |expr| {
                    try self.trackModuleCall(expr, null);
                }
            },

            .for_of_stmt => {
                const fi = self.ir_view.getForIter(node) orelse return;
                // The iterable runs once, before the loop and outside its multiplicity.
                try self.trackModuleCall(fi.iterable, null);
                // The body is walked once below, as a representative iteration.
                // Paths through zero iterations, or through differing branch
                // choices across iterations, are never emitted, so from here on
                // this handler's enumeration is a summary.
                self.summarized = true;
                const bound = self.resolveLoopBound(fi.iterable, node);
                self.retired_loop_descs.ensureUnusedCapacity(self.allocator, self.loop_stack.items.len + 1) catch |err| {
                    self.freeLoopBound(bound);
                    return err;
                };
                self.loop_stack.append(self.allocator, .{ .bound = bound }) catch |err| {
                    self.freeLoopBound(bound);
                    return err;
                };
                defer {
                    const frame = self.loop_stack.pop().?;
                    self.retireLoopBound(frame.bound);
                }
                // Walk body path (non-empty collection case)
                try self.walkPaths(fi.body);
            },

            .function_expr, .arrow_function => {
                // Don't recurse into nested function definitions
            },

            // An `assert` that is not a statement of a block reaches here: the
            // unbraced body of a branch. Its failure path is walked, and the
            // success side falls through to the caller like a body that does not
            // return. A block statement goes through `walkBlockFrom`, which also
            // continues the block under the condition.
            .assert_stmt => {
                const assert = self.ir_view.getAssertStmt(node) orelse return;
                var sides = try self.conditionSides(assert.condition);
                defer sides.deinit(self.allocator);
                try self.walkAssertFailure(assert, &sides.when_false);
            },

            // Any other tag passes each child it holds back to this walk, so a
            // new node kind is read by default. Today the tags that arrive here
            // hold nothing to walk: the parser refuses while, do-while, C-style
            // for, for-in, try, throw, and labeled statements (ZTS001), and
            // break, continue, and imports hold no return or branch.
            else => {
                var children = self.ir_view.expressionChildren(node);
                while (children.next()) |child| try self.walkPaths(child);
            },
        }
    }

    fn walkBlock(self: *PathGenerator, block: Node.BlockData) error{OutOfMemory}!void {
        try self.walkBlockFrom(block, 0, null);
    }

    /// The failure side of `assert c, e`, modeled as `if (!c) { return e; }`.
    ///
    /// A failed assert returns `e` from the enclosing function (`emitAssert` in
    /// `parser/codegen.zig`). A failed `assert c` with no message returns
    /// `undefined` (`halt` over a pushed `undefined`), and the handler
    /// runtime answers a primitive result with status 500
    /// (`extractResponseInternal` in `runtime/src/handler_instance.zig`).
    ///
    /// The condition runs on every path, so its module calls are recorded
    /// before the fork and stay for the statements after the assert. One path
    /// ends for each way the condition is false, and the module calls of `e`
    /// belong to that path only. The caller continues the success side.
    fn walkAssertFailure(self: *PathGenerator, assert: Node.AssertStmt, cases: *const ConditionCases) error{OutOfMemory}!void {
        try self.trackModuleCall(assert.condition, null);

        const saved_constraints = self.constraints.items.len;
        const saved_io = self.io_seq.items.len;
        const has_error = self.ir_view.isValid(assert.error_expr);
        for (0..cases.count()) |k| {
            if (!try self.enterCase(cases, k)) continue;
            if (self.callback_return != null) {
                try self.finishCallbackReturn(if (has_error) assert.error_expr else null);
            } else {
                var status: ResponseStatus = .{ .known = 500 };
                if (has_error) {
                    try self.trackModuleCall(assert.error_expr, null);
                    status = try self.extractExprStatus(assert.error_expr, 0);
                }
                try self.emitTestCase(status, assert.condition);
            }
            self.constraints.shrinkRetainingCapacity(saved_constraints);
            self.io_seq.shrinkRetainingCapacity(saved_io);
        }
    }

    /// The paths of a returned value. A value that is not a `match` is one
    /// leaf: its module calls are recorded and one path ends here with its
    /// status.
    ///
    /// A returned `match` forks one path for each arm, `default` included.
    /// The discriminant runs once before any arm, so its module calls are
    /// recorded before the fork and stay for every arm. Each arm saves the
    /// constraints and the I/O sequence, walks its body through this function
    /// (a nested returned `match` forks again), and restores them. An arm adds
    /// the request constraints that the equal `if` chain adds (`forkArms`).
    /// The caller drops the discriminant's calls after the last arm. The
    /// parser refuses a `match` with no arm, so the walk always reaches the
    /// first arm.
    ///
    /// Residual gaps, left open on purpose. Each leaves a behavior diff
    /// `equivalent` where the behavior changed:
    /// - a pattern on a value that is not the request method or URL (a header,
    ///   a body field), as for an `if` on the same value;
    /// - two arms with the same status that swap bodies;
    /// - a `match` that is reached through a binding that does not qualify
    ///   (`matchForks`).
    fn walkReturnedValue(self: *PathGenerator, value: NodeIndex) error{OutOfMemory}!void {
        if (self.ir_view.getTag(value) == .match_expr) {
            if (self.ir_view.getMatchExpr(value)) |match_data| {
                try self.trackModuleCall(match_data.discriminant, null);
                try self.forkArms(match_data, 0, .returned);
                return;
            }
        }
        if (self.callback_return != null) return self.finishCallbackReturn(value);
        try self.trackModuleCall(value, null);
        try self.emitTestCase(try self.extractExprStatus(value, 0), value);
    }

    /// A declaration `const r = match ...` whose match qualifies (`matchForks`)
    /// forks here, not at the statement that reads `r`. Each arm records its
    /// module calls under the declared binding, binds `r` to its body for
    /// this path, and walks the rest of the block. The flat tracker does not
    /// run for the declaration: it would record every arm's calls on every
    /// path. Returns true when it forked: the block is then walked to its end.
    fn forkBoundMatch(
        self: *PathGenerator,
        stmt_idx: NodeIndex,
        block: Node.BlockData,
        i: u16,
        after: ?*const Cont,
    ) error{OutOfMemory}!bool {
        const vd = self.ir_view.getVarDecl(stmt_idx) orelse return false;
        if (vd.init == null_node) return false;
        if (self.ir_view.getTag(vd.init) != .match_expr) return false;
        const match_data = self.ir_view.getMatchExpr(vd.init) orelse return false;
        if (!try self.matchForks(match_data)) return false;

        const key = packBindingKey(vd.binding.scope_id, vd.binding.slot);
        if (vd.kind == .@"const") try self.var_inits.put(self.allocator, key, vd.init);
        try self.trackModuleCall(match_data.discriminant, null);
        const resolvable = vd.kind == .@"const" and self.onlyReturned(key, vd.binding.name_atom);
        try self.forkArms(match_data, 0, .{ .bound = .{
            .block = block,
            .next = i + 1,
            .key = key,
            .resolvable = resolvable,
            .after = after,
        } });
        return true;
    }

    /// What a forked `match` does on each arm's path.
    const ArmFork = union(enum) {
        /// The `match` is returned: the arm body is the returned value.
        returned,
        /// The `match` is bound to `key` by a declaration in `block`, and the
        /// path continues with the statements from `next`. `resolvable` is
        /// true when `extractExprStatus` may read the arm body through the
        /// binding: a `const` whose every reference is a `return` of it.
        bound: struct {
            block: Node.BlockData,
            next: u16,
            key: u32,
            resolvable: bool,
            after: ?*const Cont,
        },
    };

    const ReturnTarget = struct {
        fork: ArmFork,
        parent: ?*const ReturnTarget,
        request_binding: ?u32,
    };

    /// Walk arm `i` of `match_data` and, for each way its pattern is false,
    /// the arms after it. An arm holds the request constraints of its
    /// pattern, and every later arm holds the negation of each earlier
    /// pattern, as the branches of an `else if` chain do. A pattern with no
    /// request constraint adds none, and the arms after it are walked once.
    /// The caller records the discriminant's module calls before this call.
    fn forkArms(
        self: *PathGenerator,
        match_data: Node.MatchExpr,
        i: u8,
        fork: ArmFork,
    ) error{OutOfMemory}!void {
        if (i >= match_data.arms_count) return;
        const arm_idx = self.ir_view.getListIndex(match_data.arms_start, i);
        const arm = self.ir_view.getMatchArm(arm_idx) orelse
            return self.forkArms(match_data, i + 1, fork);

        var positive: std.ArrayList(Constraint) = .empty;
        defer positive.deinit(self.allocator);
        var negated: ConditionCases = .{};
        defer negated.deinit(self.allocator);
        try self.armConstraints(match_data.discriminant, arm.pattern, &positive, &negated);

        const saved_constraints = self.constraints.items.len;
        const saved_io = self.io_seq.items.len;

        try self.constraints.appendSlice(self.allocator, positive.items);
        try self.walkArm(match_data.discriminant, arm, fork);
        self.constraints.shrinkRetainingCapacity(saved_constraints);
        self.io_seq.shrinkRetainingCapacity(saved_io);

        for (0..negated.count()) |k| {
            if (!try self.enterCase(&negated, k)) continue;
            try self.forkArms(match_data, i + 1, fork);
            self.constraints.shrinkRetainingCapacity(saved_constraints);
            self.io_seq.shrinkRetainingCapacity(saved_io);
        }
    }

    fn walkArm(self: *PathGenerator, discriminant: NodeIndex, arm: Node.MatchArm, fork: ArmFork) error{OutOfMemory}!void {
        if (arm.kind == .callback) return self.walkCallbackArm(discriminant, arm.body, fork);
        try self.completeArmValue(arm.body, fork);
    }

    fn walkCallbackArm(self: *PathGenerator, discriminant: NodeIndex, callback_node: NodeIndex, fork: ArmFork) error{OutOfMemory}!void {
        const callback = self.ir_view.getFunction(callback_node) orelse return;
        const target = ReturnTarget{
            .fork = fork,
            .parent = self.callback_return,
            .request_binding = self.req_binding_key,
        };
        const saved_target = self.callback_return;
        self.callback_return = &target;
        defer self.callback_return = saved_target;

        const saved_request = self.req_binding_key;
        defer self.req_binding_key = saved_request;
        var callback_key: ?u32 = null;
        defer {
            if (callback_key) |key| _ = self.var_inits.remove(key);
        }
        if (callback.params_count == 1) {
            const parameter = self.ir_view.getListIndex(callback.params_start, 0);
            if (self.ir_view.paramBinding(parameter)) |binding| {
                const key = packBindingKey(binding.scope_id, binding.slot);
                callback_key = key;
                if (self.isRequestParam(discriminant)) self.req_binding_key = key;
                const subject = self.constInit(discriminant) orelse discriminant;
                try self.var_inits.put(self.allocator, key, subject);
            }
        }

        if (self.ir_view.getTag(callback.body) == .block) {
            const block = self.ir_view.getBlock(callback.body) orelse return;
            const fallthrough = Cont{ .callback_fallthrough = &target };
            try self.walkBlockFrom(block, 0, &fallthrough);
            return;
        }
        try self.walkPaths(callback.body);
    }

    fn finishCallbackReturn(self: *PathGenerator, value: ?NodeIndex) error{OutOfMemory}!void {
        const target = self.callback_return orelse return;
        self.callback_return = target.parent;
        defer self.callback_return = target;
        const saved_request = self.req_binding_key;
        self.req_binding_key = target.request_binding;
        defer self.req_binding_key = saved_request;
        if (value) |returned| {
            try self.completeArmValue(returned, target.fork);
        } else {
            try self.completeArmFallthrough(target.fork);
        }
    }

    fn completeArmValue(self: *PathGenerator, value: NodeIndex, fork: ArmFork) error{OutOfMemory}!void {
        switch (fork) {
            .returned => try self.walkReturnedValue(value),
            .bound => |bound| {
                try self.trackModuleCall(value, bound.key);
                // A declaration is reached once on a path, so the key is free.
                if (bound.resolvable) try self.bound_arms.put(self.allocator, bound.key, value);
                defer _ = self.bound_arms.remove(bound.key);
                try self.resumeAfter(&.{ .block = .{ .data = bound.block, .next = bound.next, .after = bound.after } });
            },
        }
    }

    fn completeArmFallthrough(self: *PathGenerator, fork: ArmFork) error{OutOfMemory}!void {
        switch (fork) {
            .returned => if (self.callback_return != null)
                try self.finishCallbackReturn(null)
            else
                try self.emitTestCase(.{ .known = 500 }, null_node),
            .bound => |bound| {
                if (bound.resolvable) try self.bound_arms.put(self.allocator, bound.key, null_node);
                defer _ = self.bound_arms.remove(bound.key);
                try self.resumeAfter(&.{ .block = .{ .data = bound.block, .next = bound.next, .after = bound.after } });
            },
        }
    }

    /// The request constraints of one arm. `positive` receives the
    /// constraints that hold when the pattern matches. `negated` receives each
    /// way the pattern is false, as `conditionSides` does for `&&`: `[not a]`,
    /// then `[a, not b]`. A test that carries no request constraint still
    /// gets its case, holding only the earlier constraints. A `default` arm
    /// adds nothing, and no arm follows it.
    fn armConstraints(
        self: *PathGenerator,
        discriminant: NodeIndex,
        pattern: NodeIndex,
        positive: *std.ArrayList(Constraint),
        negated: *ConditionCases,
    ) error{OutOfMemory}!void {
        if (pattern == null_node) return;
        var tests: std.ArrayList(?Constraint) = .empty;
        defer tests.deinit(self.allocator);
        try self.patternTests(discriminant, pattern, &tests);

        // A record pattern whose fields are all bindings tests nothing.
        if (tests.items.len == 0) {
            try negated.add(self.allocator, &.{});
            return;
        }
        var held: std.ArrayList(Constraint) = .empty;
        defer held.deinit(self.allocator);
        for (tests.items) |test_constraint| {
            const negation: ?Constraint = if (test_constraint) |c| negateConstraint(c) else null;
            const last: []const Constraint = if (negation) |*n| n[0..1] else &.{};
            try negated.add(self.allocator, &.{ held.items, last });
            if (test_constraint) |c| {
                try held.append(self.allocator, c);
                try positive.append(self.allocator, c);
            }
        }
    }

    /// The tests that an arm pattern runs, in order. An entry is the request
    /// constraint of the test, or null when the test constrains nothing the
    /// generator solves. Only two shapes yield a constraint: a string literal
    /// against `req.method` or `req.url` (as `extractLiteralComparison` reads
    /// it), and a record pattern on the request parameter whose field
    /// `method`, `url`, or `path` is a string literal. A field bound to a name
    /// cannot fail and adds no entry.
    fn patternTests(
        self: *PathGenerator,
        discriminant: NodeIndex,
        pattern: NodeIndex,
        out: *std.ArrayList(?Constraint),
    ) error{OutOfMemory}!void {
        const tag = self.ir_view.getTag(pattern) orelse return out.append(self.allocator, null);
        switch (tag) {
            .lit_string => try out.append(self.allocator, self.extractLiteralComparison(discriminant, pattern)),
            .match_pattern => {
                if (!self.isRequestParam(discriminant)) return out.append(self.allocator, null);
                const record = self.ir_view.getMatchPattern(pattern) orelse return out.append(self.allocator, null);
                var j: u8 = 0;
                while (j < record.props_count) : (j += 1) {
                    const prop_idx = self.ir_view.getListIndex(record.props_start, j);
                    const prop = self.ir_view.getProperty(prop_idx) orelse {
                        try out.append(self.allocator, null);
                        continue;
                    };
                    if (prop.value != null_node and self.ir_view.getTag(prop.value) == .identifier) continue;
                    try out.append(self.allocator, self.recordFieldConstraint(prop));
                }
            },
            // exhaustive: an array pattern, a type test, or a literal that is not a string constrains no request field, so the arm adds none and every arm stays walked.
            else => try out.append(self.allocator, null),
        }
    }

    /// The constraint of one record pattern field on the request, or null.
    fn recordFieldConstraint(self: *const PathGenerator, prop: Node.PropertyExpr) ?Constraint {
        if (prop.value == null_node) return null;
        if (self.ir_view.getTag(prop.value) != .lit_string) return null;
        const key_idx = self.ir_view.getStringIdx(prop.key) orelse return null;
        const key = self.ir_view.getString(key_idx) orelse return null;
        const value_idx = self.ir_view.getStringIdx(prop.value) orelse return null;
        const value = self.ir_view.getString(value_idx) orelse return null;
        if (std.mem.eql(u8, key, "method")) return .{ .req_method = value };
        if (std.mem.eql(u8, key, "url") or std.mem.eql(u8, key, "path")) return .{ .req_url = value };
        return null;
    }

    /// The key of the binding that `node` reads, or null when `node` is not a
    /// name. A name that a closure captures carries an index into the captures
    /// of that closure. The index can equal the slot of a parameter of the
    /// closure, so a captured name has no key.
    fn bindingKey(self: *const PathGenerator, node: NodeIndex) ?u32 {
        if (self.ir_view.getTag(node) != .identifier) return null;
        const binding = self.ir_view.getBinding(node) orelse return null;
        if (binding.kind == .upvalue) return null;
        return packBindingKey(binding.scope_id, binding.slot);
    }

    /// The initializer of the `const` that `node` reads, or null.
    fn constInit(self: *const PathGenerator, node: NodeIndex) ?NodeIndex {
        return self.var_inits.get(self.bindingKey(node) orelse return null);
    }

    fn isRequestParam(self: *const PathGenerator, node: NodeIndex) bool {
        const req_key = self.req_binding_key orelse return false;
        return self.bindingKey(node) == req_key;
    }

    /// Whether a `match` bound to a name forks at its declaration: at least
    /// one arm body is a `Response` helper call or holds a module call. A
    /// `match` of pure values does not fork, so its pattern and value changes
    /// stay the blindness of a pure computation.
    fn matchForks(self: *PathGenerator, match_data: Node.MatchExpr) error{OutOfMemory}!bool {
        var i: u8 = 0;
        while (i < match_data.arms_count) : (i += 1) {
            const arm_idx = self.ir_view.getListIndex(match_data.arms_start, i);
            const arm = self.ir_view.getMatchArm(arm_idx) orelse continue;
            const value = if (arm.kind == .callback) value: {
                const callback = self.ir_view.getFunction(arm.body) orelse return true;
                // An expression callback has a single synthetic return.
                // Walk block callbacks as paths so their statements are kept.
                if (self.ir_view.getTag(callback.body) != .return_stmt) return true;
                break :value self.ir_view.getOptValue(callback.body) orelse return true;
            } else arm.body;
            if (self.ir_view.getTag(value)) |tag| {
                if (tag == .call) {
                    if (self.ir_view.getCall(value)) |call| {
                        if (self.responseHelperName(call.callee) != null) return true;
                    }
                }
            }
            const before = self.io_seq.items.len;
            try self.trackModuleCall(value, null);
            const found = self.io_seq.items.len > before;
            self.io_seq.shrinkRetainingCapacity(before);
            if (found) return true;
        }
        return false;
    }

    /// Whether every reference to the declared name is a `return` of the name
    /// itself. Any other reference can change or share the value before it is
    /// returned: an assignment (`r = x`, `r.status = x`), an alias whose
    /// member is written (`const q = r; q.status = x`), an argument that a
    /// helper writes, or a closure that writes the name. So the arm body is
    /// the returned value only when no other reference exists. A closure
    /// names the binding as an upvalue with a different key, so an upvalue
    /// with the same name counts as a reference.
    fn onlyReturned(self: *const PathGenerator, key: u32, name_atom: u32) bool {
        var references: usize = 0;
        var returned: usize = 0;
        for (self.ir_view.store.tags.items, 0..) |tag, idx| {
            const node: NodeIndex = @intCast(idx);
            if (tag == .identifier) {
                if (self.namesBinding(node, key, name_atom)) references += 1;
            } else if (tag == .return_stmt) {
                const value = self.ir_view.getOptValue(node) orelse continue;
                if (self.ir_view.getTag(value) == .identifier and self.namesBinding(value, key, name_atom)) returned += 1;
            }
        }
        return references == returned;
    }

    /// Whether an identifier reads the binding `key`, or is an upvalue with
    /// the binding's name.
    fn namesBinding(self: *const PathGenerator, node: NodeIndex, key: u32, name_atom: u32) bool {
        const binding = self.ir_view.getBinding(node) orelse return false;
        if (binding.kind == .upvalue) return binding.name_atom == name_atom;
        return packBindingKey(binding.scope_id, binding.slot) == key;
    }

    /// What a path runs after the branch of an `if` that does not return: the
    /// statements of `block` from `next`, and then `after`.
    const Cont = union(enum) {
        block: struct {
            data: Node.BlockData,
            next: u16,
            after: ?*const Cont,
        },
        callback_fallthrough: *const ReturnTarget,
    };

    fn resumeAfter(self: *PathGenerator, after: ?*const Cont) error{OutOfMemory}!void {
        const cont = after orelse return;
        if (self.walkEnded()) return;
        switch (cont.*) {
            .block => |block| try self.walkBlockFrom(block.data, block.next, block.after),
            .callback_fallthrough => |target| {
                const saved_target = self.callback_return;
                self.callback_return = target;
                defer self.callback_return = saved_target;
                try self.finishCallbackReturn(null);
            },
        }
    }

    /// Walk `block` from statement `first`, then `after`. A caller that walks a
    /// block as a barrier (a loop body, a `case`) passes null: the paths of
    /// the block end with it.
    fn walkBlockFrom(
        self: *PathGenerator,
        block: Node.BlockData,
        first: u16,
        after: ?*const Cont,
    ) error{OutOfMemory}!void {
        var i: u16 = first;
        while (i < block.stmts_count) : (i += 1) {
            const stmt_idx = self.ir_view.getListIndex(block.stmts_start, i);
            const stmt_tag = self.ir_view.getTag(stmt_idx) orelse continue;

            if (stmt_tag == .var_decl) {
                if (try self.forkBoundMatch(stmt_idx, block, i, after)) return;
            }

            if (stmt_tag == .assert_stmt) {
                // `assert c, e` is `if (!c) { return e; }`: the failure paths end
                // here, and the rest of the block runs under `c`.
                const assert = self.ir_view.getAssertStmt(stmt_idx) orelse continue;
                var sides = try self.conditionSides(assert.condition);
                defer sides.deinit(self.allocator);
                try self.walkAssertFailure(assert, &sides.when_false);
                const passed = &sides.when_true;
                if (self.loop_stack.items.len == 0) {
                    const rest: Cont = .{ .block = .{ .data = block, .next = i + 1, .after = after } };
                    return self.walkBranchCases(passed, null_node, &rest);
                }
                // A loop body does not fork (`ifForks`). The rest of it holds
                // the constraints of `c` only when `c` is true in one way.
                if (passed.count() == 1) try self.constraints.appendSlice(self.allocator, passed.slice(0));
                continue;
            }

            if (stmt_tag == .if_stmt) {
                // The statements after the `if` are its continuation, so a
                // branch that does not return can run them on its own path.
                const rest: Cont = .{ .block = .{ .data = block, .next = i + 1, .after = after } };
                try self.walkIfThen(stmt_idx, &rest);
                return;
            }

            try self.walkPaths(stmt_idx);

            // If this statement always returns, remaining statements are unreachable
            if (stmt_tag == .return_stmt) return;
        }
        try self.resumeAfter(after);
    }

    /// Walk the `if` statement `stmt_idx` and then `after`, the statements that
    /// follow it.
    ///
    /// A branch that does not return and holds a module call forks the
    /// continuation (`forkIf`): the path that took the branch keeps the
    /// branch's calls and the condition as a constraint, and the other path
    /// keeps the negation. Walking such a branch and then restoring the I/O
    /// sequence dropped its calls from every path.
    ///
    /// Any other `if` keeps the older shape: a then-branch that returns forks
    /// one path and the fall-through continues; both branches returning ends
    /// the walk; a branch with no module call that does not return is walked
    /// for the paths it ends, and the statements after the `if` follow.
    ///
    /// A then-branch that returns beside an else-branch that falls through
    /// forks too (`ifForks`), so the statements after the `if` are walked
    /// through the else-branch. Inside a loop body nothing forks: the calls of
    /// a falling branch are recorded flat, under the loop's multiplicity.
    fn walkIfThen(self: *PathGenerator, stmt_idx: NodeIndex, after: ?*const Cont) error{OutOfMemory}!void {
        const if_s = self.ir_view.getIfStmt(stmt_idx) orelse return self.resumeAfter(after);
        if (try self.ifForks(if_s)) return self.forkIf(if_s, after);

        const then_always = self.ir_view.returnStatus(if_s.then_branch) == .always;
        if (then_always and if_s.else_branch != null_node) {
            // Both branches return: fork and stop. In a loop body an
            // else-branch that falls through keeps its calls in the record.
            try self.walkPaths(stmt_idx);
            if (self.loop_stack.items.len > 0 and self.ir_view.returnStatus(if_s.else_branch) != .always) {
                try self.trackModuleCall(if_s.else_branch, null);
            }
        } else if (then_always) {
            // The then-branch returns and there is no else: the false side is
            // the fall-through.
            try self.forkIf(if_s, after);
        } else {
            // Neither always returns: just recurse normally
            try self.walkPaths(stmt_idx);
            if (self.loop_stack.items.len > 0) {
                // A loop body is walked once and does not fork (`ifForks`), so
                // the calls of a branch that falls through stay in the record
                // under the loop's multiplicity, as if they ran. Over-recording
                // makes an edit `breaking`, never `equivalent`, and adds no path.
                try self.trackModuleCall(if_s.then_branch, null);
                if (if_s.else_branch != null_node and self.ir_view.returnStatus(if_s.else_branch) != .always) {
                    try self.trackModuleCall(if_s.else_branch, null);
                }
            }
            try self.resumeAfter(after);
        }
    }

    /// Whether an `if` forks its continuation: a branch that can fall through
    /// holds a module call or a conditional return, or one branch returns
    /// while the other falls through. Not inside a loop body, which is walked
    /// once as a representative iteration and ends with the loop.
    fn ifForks(self: *PathGenerator, if_s: Node.IfStmt) error{OutOfMemory}!bool {
        if (self.loop_stack.items.len > 0) return false;
        const then_always = self.ir_view.returnStatus(if_s.then_branch) == .always;
        const else_always = if_s.else_branch != null_node and self.ir_view.returnStatus(if_s.else_branch) == .always;
        if (then_always and else_always) return false;
        // A then-branch that returns beside an else-branch that falls through:
        // the paths after the `if` run only through the else-branch.
        if (if_s.else_branch != null_node and then_always and !else_always) return true;
        // A branch with a nested conditional return (e.g. `if (!res.ok) { if (c) return 502; }`)
        // must fork `after` so its fall-through path retains this `if`'s
        // constraints instead of merging unconstrained into `after` and
        // bypassing fault coverage.
        if (!then_always and (self.stmtMayReturn(if_s.then_branch) or try self.branchHasCall(if_s.then_branch))) return true;
        if (if_s.else_branch == null_node) return false;
        return self.stmtMayReturn(if_s.else_branch) or (!else_always and try self.branchHasCall(if_s.else_branch));
    }

    fn stmtMayReturn(self: *const PathGenerator, node: NodeIndex) bool {
        if (node == null_node) return false;
        const tag = self.ir_view.getTag(node) orelse return false;
        return switch (tag) {
            .return_stmt => true,
            .block, .program => blk: {
                const block = self.ir_view.getBlock(node) orelse break :blk false;
                var i: u16 = 0;
                while (i < block.stmts_count) : (i += 1) {
                    const stmt_idx = self.ir_view.getListIndex(block.stmts_start, i);
                    if (self.stmtMayReturn(stmt_idx)) break :blk true;
                }
                break :blk false;
            },
            .if_stmt => blk: {
                const if_s = self.ir_view.getIfStmt(node) orelse break :blk false;
                break :blk self.stmtMayReturn(if_s.then_branch) or self.stmtMayReturn(if_s.else_branch);
            },
            .for_of_stmt => blk: {
                const fi = self.ir_view.getForIter(node) orelse break :blk false;
                break :blk self.stmtMayReturn(fi.body);
            },
            // exhaustive: nested function literals return from themselves, not
            // the enclosing handler; other statements cannot return.
            else => false,
        };
    }

    fn branchHasCall(self: *PathGenerator, branch: NodeIndex) error{OutOfMemory}!bool {
        const before = self.io_seq.items.len;
        try self.trackModuleCall(branch, null);
        const found = self.io_seq.items.len > before;
        self.io_seq.shrinkRetainingCapacity(before);
        return found;
    }

    /// Fork the continuation at an `if`. The condition runs before the fork,
    /// so its module calls belong to both paths. The then-branch runs under
    /// each way the condition is true, and the else-branch, or nothing, under
    /// each way it is false. Each then continues with `after`.
    fn forkIf(self: *PathGenerator, if_s: Node.IfStmt, after: ?*const Cont) error{OutOfMemory}!void {
        if (self.walkEnded()) return;
        try self.trackModuleCall(if_s.condition, null);
        var sides = try self.conditionSides(if_s.condition);
        defer sides.deinit(self.allocator);
        try self.walkBranchCases(&sides.when_true, if_s.then_branch, after);
        try self.walkBranchCases(&sides.when_false, if_s.else_branch, after);
    }

    /// Walk `branch`, then `after`, once for each case.
    fn walkBranchCases(
        self: *PathGenerator,
        cases: *const ConditionCases,
        branch: NodeIndex,
        after: ?*const Cont,
    ) error{OutOfMemory}!void {
        const saved_constraints = self.constraints.items.len;
        const saved_io = self.io_seq.items.len;
        for (0..cases.count()) |k| {
            if (!try self.enterCase(cases, k)) continue;
            try self.walkBranch(branch, after);
            self.constraints.shrinkRetainingCapacity(saved_constraints);
            self.io_seq.shrinkRetainingCapacity(saved_io);
        }
    }

    /// Walk one branch of a forked `if`, then `after`. A null branch is the
    /// missing else: only `after` runs. A branch that always returns ends its
    /// paths itself.
    fn walkBranch(self: *PathGenerator, branch: NodeIndex, after: ?*const Cont) error{OutOfMemory}!void {
        if (branch == null_node) return self.resumeAfter(after);
        if (self.ir_view.returnStatus(branch) == .always) return self.walkPaths(branch);
        switch (self.ir_view.getTag(branch) orelse return self.resumeAfter(after)) {
            .block => {
                const block = self.ir_view.getBlock(branch) orelse return self.resumeAfter(after);
                try self.walkBlockFrom(block, 0, after);
            },
            .if_stmt => try self.walkIfThen(branch, after),
            .assert_stmt => {
                const assert = self.ir_view.getAssertStmt(branch) orelse return self.resumeAfter(after);
                var sides = try self.conditionSides(assert.condition);
                defer sides.deinit(self.allocator);
                try self.walkAssertFailure(assert, &sides.when_false);
                try self.walkBranchCases(&sides.when_true, null_node, after);
            },
            // A single unbraced statement.
            else => {
                try self.walkPaths(branch);
                try self.resumeAfter(after);
            },
        }
    }

    // -------------------------------------------------------------------
    // Phase 3: Constraint extraction from conditions
    // -------------------------------------------------------------------

    /// The ways a condition can take one value, each as the constraints that
    /// hold on the path that reaches it. `a && b` is false when `a` is false,
    /// or when `a` is true and `b` is false, so the negation of every conjunct
    /// on one path is not the complement of the then-path.
    const ConditionCases = struct {
        constraints: std.ArrayList(Constraint) = .empty,
        spans: std.ArrayList(Span) = .empty,

        const Span = struct { start: usize, len: usize };

        fn deinit(self: *ConditionCases, allocator: std.mem.Allocator) void {
            self.constraints.deinit(allocator);
            self.spans.deinit(allocator);
        }

        fn count(self: *const ConditionCases) usize {
            return self.spans.items.len;
        }

        fn slice(self: *const ConditionCases, k: usize) []const Constraint {
            const span = self.spans.items[k];
            return self.constraints.items[span.start..][0..span.len];
        }

        /// Append `parts` joined as one case, unless an equal case exists.
        fn add(
            self: *ConditionCases,
            allocator: std.mem.Allocator,
            parts: []const []const Constraint,
        ) error{OutOfMemory}!void {
            const start = self.constraints.items.len;
            for (parts) |part| try self.constraints.appendSlice(allocator, part);
            const added = self.constraints.items[start..];
            for (0..self.count()) |k| {
                const existing = self.slice(k);
                if (existing.len != added.len) continue;
                for (existing, added) |a, b| {
                    if (!constraintEql(a, b)) break;
                } else {
                    self.constraints.shrinkRetainingCapacity(start);
                    return;
                }
            }
            try self.spans.append(allocator, .{ .start = start, .len = added.len });
        }
    };

    /// The cases in which a condition is true, and those in which it is false.
    /// Each list always holds at least one case.
    const ConditionSides = struct {
        when_true: ConditionCases = .{},
        when_false: ConditionCases = .{},

        fn deinit(self: *ConditionSides, allocator: std.mem.Allocator) void {
            self.when_true.deinit(allocator);
            self.when_false.deinit(allocator);
        }
    };

    /// Both sides of `cond`, in one pass over its operands.
    ///
    /// A chain of one operator decides in one of two ways. `c1 && ... && cn` is
    /// true, and `c1 || ... || cn` is false, only when every operand takes that
    /// value: each case joins one case of every operand. For the other value,
    /// one operand `ci` decides and `c1..c(i-1)` have the opposite value: each
    /// case joins one case of each of them. An operand with no constraint still
    /// gets its case, holding only the constraints of the earlier operands.
    ///
    /// Short-circuit evaluation never reads the operands after `ci`, so a
    /// failable call that one of them tests can still have failed: each such
    /// test adds a case with its failure.
    fn conditionSides(self: *PathGenerator, cond: NodeIndex) error{OutOfMemory}!ConditionSides {
        const subject = self.ir_view.unwrapTransparent(cond);
        if (self.notOperand(subject)) |operand| {
            var sides = try self.conditionSides(operand);
            std.mem.swap(ConditionCases, &sides.when_true, &sides.when_false);
            return sides;
        }

        var sides: ConditionSides = .{};
        errdefer sides.deinit(self.allocator);
        const op = self.chainOp(subject) orelse {
            const holds = self.extractConditionConstraint(subject);
            const fails = if (holds) |c| negateConstraint(c) else null;
            try sides.when_true.add(self.allocator, &.{if (holds) |*c| c[0..1] else &.{}});
            try sides.when_false.add(self.allocator, &.{if (fails) |*c| c[0..1] else &.{}});
            return sides;
        };

        var operands: std.ArrayList(NodeIndex) = .empty;
        defer operands.deinit(self.allocator);
        try self.collectOperands(subject, op, &operands);

        // `every` holds the cases in which all operands so far take the value
        // that does not decide, and `one` those in which an operand decided.
        const every = if (op == .and_op) &sides.when_true else &sides.when_false;
        const one = if (op == .and_op) &sides.when_false else &sides.when_true;
        try every.add(self.allocator, &.{});
        var skipped: std.ArrayList(Constraint) = .empty;
        defer skipped.deinit(self.allocator);
        for (operands.items, 0..) |operand, i| {
            var operand_sides = try self.conditionSides(operand);
            defer operand_sides.deinit(self.allocator);
            const deciding = if (op == .and_op) &operand_sides.when_false else &operand_sides.when_true;
            const passing = if (op == .and_op) &operand_sides.when_true else &operand_sides.when_false;

            skipped.clearRetainingCapacity();
            for (operands.items[i + 1 ..]) |later| try self.collectFailures(later, &skipped);
            try self.joinCases(one, every, deciding, skipped.items);

            var joined: ConditionCases = .{};
            defer joined.deinit(self.allocator);
            try self.joinCases(&joined, every, passing, &.{});
            std.mem.swap(ConditionCases, every, &joined);
        }
        return sides;
    }

    /// Add to `out` each case of `first` joined with each case of `second`, and
    /// that case again with each constraint of `extras`.
    fn joinCases(
        self: *PathGenerator,
        out: *ConditionCases,
        first: *const ConditionCases,
        second: *const ConditionCases,
        extras: []const Constraint,
    ) error{OutOfMemory}!void {
        for (0..first.count()) |i| {
            for (0..second.count()) |k| {
                if (out.count() >= MAX_CONDITION_CASES) {
                    self.cases_truncated = true;
                    return;
                }
                try out.add(self.allocator, &.{ first.slice(i), second.slice(k) });
                for (extras) |*extra| {
                    try out.add(self.allocator, &.{ first.slice(i), second.slice(k), extra[0..1] });
                }
            }
        }
    }

    /// The operand of a `!`, or null for any other condition.
    fn notOperand(self: *const PathGenerator, node: NodeIndex) ?NodeIndex {
        if (self.ir_view.getTag(node) != .unary_op) return null;
        const unary = self.ir_view.getUnary(node) orelse return null;
        return if (unary.op == .not) unary.operand else null;
    }

    /// The operator of an `&&` or `||` chain, or null for any other condition.
    fn chainOp(self: *const PathGenerator, node: NodeIndex) ?ir.BinaryOp {
        if (self.ir_view.getTag(node) != .binary_op) return null;
        const bin = self.ir_view.getBinary(node) orelse return null;
        return if (bin.op == .and_op or bin.op == .or_op) bin.op else null;
    }

    /// Flatten a chain of `op` into its operands, left to right.
    fn collectOperands(
        self: *const PathGenerator,
        cond: NodeIndex,
        op: ir.BinaryOp,
        out: *std.ArrayList(NodeIndex),
    ) error{OutOfMemory}!void {
        const subject = self.ir_view.unwrapTransparent(cond);
        if (self.chainOp(subject) == op) {
            const bin = self.ir_view.getBinary(subject).?;
            try self.collectOperands(bin.left, op, out);
            try self.collectOperands(bin.right, op, out);
            return;
        }
        try out.append(self.allocator, subject);
    }

    /// The failure of each call that a skipped condition tests.
    fn collectFailures(self: *PathGenerator, cond: NodeIndex, out: *std.ArrayList(Constraint)) error{OutOfMemory}!void {
        const subject = self.ir_view.unwrapTransparent(cond);
        if (self.notOperand(subject)) |operand| return self.collectFailures(operand, out);
        if (self.chainOp(subject) != null) {
            const bin = self.ir_view.getBinary(subject).?;
            try self.collectFailures(bin.left, out);
            try self.collectFailures(bin.right, out);
            return;
        }
        const c = self.extractConditionConstraint(subject) orelse return;
        if (c.isFailure()) return out.append(self.allocator, c);
        const negated = negateConstraint(c);
        if (negated.isFailure()) try out.append(self.allocator, negated);
    }

    /// Put the constraints of case `k` on the path. False when the case adds no
    /// path: the walk is at a limit, or a constraint of the case conflicts
    /// with one on the path. `emitTestCase` drops such a path, and walking it to
    /// each of its ends costs time exponential in the number of forks.
    fn enterCase(self: *PathGenerator, cases: *const ConditionCases, k: usize) error{OutOfMemory}!bool {
        if (self.walk_steps >= MAX_WALK_STEPS or (k > 0 and self.path_count >= MAX_PATHS)) return false;
        self.walk_steps += 1;
        const base = self.constraints.items.len;
        try self.constraints.appendSlice(self.allocator, cases.slice(k));
        for (base..self.constraints.items.len) |i| {
            if (!self.conflictsWithEarlier(i) and try self.statusCanHold(self.constraints.items[i])) continue;
            self.constraints.shrinkRetainingCapacity(base);
            return false;
        }
        return true;
    }

    /// Whether some response satisfies `c` and each other test of the status or
    /// of `ok` of its call. True for a constraint that tests neither.
    fn statusCanHold(self: *const PathGenerator, c: Constraint) error{OutOfMemory}!bool {
        const site = switch (c) {
            .status_is => |s| s.stub.call_site,
            .result_ok, .result_not_ok => |info| info.call_site,
            .req_method, .req_method_not, .req_url, .req_url_not, .stub_truthy, .stub_falsy => return true,
        };
        return try self.solveStatus(site) != null;
    }

    /// The constraint that holds where `subject` is true, or null when the
    /// generator solves none. The caller splits each `!`, `&&`, and `||`, and
    /// each transparent wrapper, before it asks.
    fn extractConditionConstraint(self: *PathGenerator, subject: NodeIndex) ?Constraint {
        const tag = self.ir_view.getTag(subject) orelse return null;

        switch (tag) {
            .binary_op => {
                const bin = self.ir_view.getBinary(subject) orelse return null;

                if (self.extractStatusComparison(bin)) |c| return c;

                if (bin.op == .strict_eq or bin.op == .strict_neq) {
                    // Check pattern: identifier === "literal"
                    if (self.extractLiteralComparison(bin.left, bin.right)) |c| {
                        return if (bin.op == .strict_eq) c else negateConstraint(c);
                    }
                    // Reverse: "literal" === identifier
                    if (self.extractLiteralComparison(bin.right, bin.left)) |c| {
                        return if (bin.op == .strict_eq) c else negateConstraint(c);
                    }
                    if (self.extractOptionalAbsentComparison(bin.left, bin.right)) |c| {
                        return if (bin.op == .strict_eq) c else negateConstraint(c);
                    }
                    if (self.extractOptionalAbsentComparison(bin.right, bin.left)) |c| {
                        return if (bin.op == .strict_eq) c else negateConstraint(c);
                    }
                }
            },

            .identifier => {
                // Only a boolean-returning module value is a legal direct
                // condition in the boolean-only profile.
                return self.extractBooleanConstraint(subject);
            },

            .member_access => {
                // if (result.ok) pattern
                return self.extractResultOkConstraint(subject);
            },

            .call => {
                return self.extractBooleanCallConstraint(subject);
            },

            // exhaustive: an unrecognized condition adds no constraint and both branches stay walked, so no path is dropped.
            else => {},
        }

        return null;
    }

    fn extractLiteralComparison(self: *PathGenerator, id_node: NodeIndex, lit_node: NodeIndex) ?Constraint {
        const lit_tag = self.ir_view.getTag(lit_node) orelse return null;
        if (lit_tag != .lit_string) return null;

        const str_idx = self.ir_view.getStringIdx(lit_node) orelse return null;
        const value = self.ir_view.getString(str_idx) orelse return null;

        // A direct `req.method === "POST"` or `req.url === "/x"`.
        if (self.isReqMemberAccess(id_node, "method")) return .{ .req_method = value };
        if (self.isReqMemberAccess(id_node, "url") or self.isReqMemberAccess(id_node, "path")) return .{ .req_url = value };

        const key = self.bindingKey(id_node) orelse return null;

        // Direct req.method / req.url comparisons
        if (self.req_binding_key) |req_key| {
            if (key == req_key) return null; // comparing request itself, not a property
        }

        if (self.method_binding_key) |mk| {
            if (key == mk) return .{ .req_method = value };
        }

        if (self.url_binding_key) |uk| {
            if (key == uk) return .{ .req_url = value };
        }

        // Check if this binding was initialized from req.method or req.url
        if (self.var_inits.get(key)) |init_node| {
            if (self.isReqMemberAccess(init_node, "method")) return .{ .req_method = value };
            if (self.isReqMemberAccess(init_node, "url") or self.isReqMemberAccess(init_node, "path")) return .{ .req_url = value };
        }

        return null;
    }

    fn extractBooleanConstraint(self: *PathGenerator, id_node: NodeIndex) ?Constraint {
        // Check if this binding was initialized from a module call
        const init_node = self.constInit(id_node) orelse return null;
        const init_tag = self.ir_view.getTag(init_node) orelse return null;

        if (init_tag == .call) {
            const call = self.ir_view.getCall(init_node) orelse return null;
            if (self.getCalleeMeta(call.callee)) |meta| {
                if (meta.returns != .boolean) return null;
                return .{ .stub_truthy = .{ .module = meta.module, .func = meta.func, .returns = meta.returns, .call_site = init_node } };
            }
        }

        return null;
    }

    fn extractBooleanCallConstraint(self: *PathGenerator, call_node: NodeIndex) ?Constraint {
        const call = self.ir_view.getCall(call_node) orelse return null;
        if (self.getCalleeMeta(call.callee)) |meta| {
            if (meta.returns != .boolean) return null;
            return .{ .stub_truthy = .{ .module = meta.module, .func = meta.func, .returns = meta.returns, .call_site = call_node } };
        }
        return null;
    }

    fn extractOptionalAbsentComparison(
        self: *PathGenerator,
        value_node: NodeIndex,
        undefined_node: NodeIndex,
    ) ?Constraint {
        if (self.ir_view.getTag(undefined_node) != .lit_undefined) return null;
        const init_node = self.constInit(value_node) orelse return null;
        if (self.ir_view.getTag(init_node) != .call) return null;
        const call = self.ir_view.getCall(init_node) orelse return null;
        const meta = self.getCalleeMeta(call.callee) orelse return null;
        switch (meta.returns) {
            .optional_string, .optional_object, .optional_number => {},
            .boolean,
            .number,
            .string,
            .object,
            .undefined,
            .unknown,
            .result,
            .result_list,
            .result_fn,
            .dict,
            .bytes,
            => return null,
        }
        return .{ .stub_falsy = .{ .module = meta.module, .func = meta.func, .returns = meta.returns, .call_site = init_node } };
    }

    /// `x.status OP n` or `n OP x.status`, where `x` is bound to a call of an
    /// `ok`-record export and `n` is a numeric literal. When the comparison is
    /// the complement of `ok` it forks like `x.ok`: the side that holds on the
    /// failure status gets `result_not_ok`, the other `result_ok`. Any other
    /// comparison that splits the statuses gets a `status_is` constraint.
    /// The returned constraint holds where the comparison is true.
    fn extractStatusComparison(self: *PathGenerator, bin: Node.BinaryExpr) ?Constraint {
        var call_site: NodeIndex = undefined;
        var comparison: status_check.Comparison = undefined;
        if (self.statusMemberCall(bin.left)) |site| {
            const shape = status_check.shape(self.ir_view, bin, true) orelse return null;
            call_site = site;
            comparison = shape.comparison;
        } else if (self.statusMemberCall(bin.right)) |site| {
            const shape = status_check.shape(self.ir_view, bin, false) orelse return null;
            call_site = site;
            comparison = shape.comparison;
        } else return null;

        const call = self.ir_view.getCall(call_site) orelse return null;
        const meta = self.getCalleeMeta(call.callee) orelse return null;
        const info: StubInfo = .{
            .module = meta.module,
            .func = meta.func,
            .returns = meta.returns,
            .call_site = call_site,
        };
        return switch (status_check.classify(comparison)) {
            .constant => null,
            .plain => .{ .status_is = .{ .stub = info, .comparison = comparison, .expect = true } },
            .fork => |failure_side| if (failure_side) .{ .result_not_ok = info } else .{ .result_ok = info },
        };
    }

    /// The call site when `node` is `x.status` and `x` is an identifier bound
    /// to a call of an `ok`-record export.
    fn statusMemberCall(self: *PathGenerator, node: NodeIndex) ?NodeIndex {
        if (self.ir_view.getTag(node) != .member_access) return null;
        const member = self.ir_view.getMember(node) orelse return null;
        const prop_name = self.resolveAtomName(member.property) orelse return null;
        if (!std.mem.eql(u8, prop_name, "status")) return null;
        const init_node = self.constInit(member.object) orelse return null;
        if (self.ir_view.getTag(init_node) != .call) return null;
        const call = self.ir_view.getCall(init_node) orelse return null;
        const meta = self.getCalleeMeta(call.callee) orelse return null;
        if (!meta.ok_record) return null;
        return init_node;
    }

    fn extractResultOkConstraint(self: *PathGenerator, member_node: NodeIndex) ?Constraint {
        const member = self.ir_view.getMember(member_node) orelse return null;
        const prop_name = self.resolveAtomName(member.property) orelse return null;
        if (!std.mem.eql(u8, prop_name, "ok")) return null;

        // The object must be a name bound to a call that produces a result.
        const init_node = self.constInit(member.object) orelse return null;
        const init_tag = self.ir_view.getTag(init_node) orelse return null;

        if (init_tag == .call) {
            const call = self.ir_view.getCall(init_node) orelse return null;
            if (self.getCalleeMeta(call.callee)) |meta| {
                if (meta.returns == .result or meta.ok_record) {
                    return .{ .result_ok = .{ .module = meta.module, .func = meta.func, .returns = meta.returns, .call_site = init_node } };
                }
            }
        }

        return null;
    }

    fn negateConstraint(c: Constraint) Constraint {
        return switch (c) {
            .req_method => |m| .{ .req_method_not = m },
            .req_method_not => |m| .{ .req_method = m },
            .req_url => |u| .{ .req_url_not = u },
            .req_url_not => |u| .{ .req_url = u },
            .stub_truthy => |info| .{ .stub_falsy = info },
            .stub_falsy => |info| .{ .stub_truthy = info },
            .result_ok => |info| .{ .result_not_ok = info },
            .result_not_ok => |info| .{ .result_ok = info },
            .status_is => |s| .{ .status_is = .{ .stub = s.stub, .comparison = s.comparison, .expect = !s.expect } },
        };
    }

    // -------------------------------------------------------------------
    // I/O call tracking
    // -------------------------------------------------------------------

    fn trackModuleCall(self: *PathGenerator, node: NodeIndex, binding_key: ?u32) error{OutOfMemory}!void {
        return self.trackModuleCallUnder(node, binding_key, false);
    }

    /// Record every module call in the expression at `node`, in evaluation
    /// order: the callee and the arguments (left to right) before the call
    /// that consumes them, and the operands of an operator left to right.
    ///
    /// `binding_key` and `under_nullish` describe `node` itself and are not
    /// passed to its children. `binding_key` names the `const` that the whole
    /// initializer is bound to. `under_nullish` is true when `node` is the
    /// left operand of `??`: the fallback then answers an absent value from an
    /// optional-returning export.
    ///
    /// A call that runs only on some paths is recorded as if it ran: the right
    /// operand of `??`, `&&`, and `||`, and both branches of a ternary or the
    /// arms of a `match`, in source order. The tracker has no per-call
    /// condition, and forking the enumeration at an expression would change
    /// the path set of every handler that holds one. A missed call is the
    /// unsound direction for a behavior diff, because the diff would read an
    /// edit that adds or removes the call as equivalent. An extra record only
    /// makes such an edit `breaking`, which is conservative.
    ///
    /// A function written inline as an argument of a call, such as the callback
    /// of `items.map((x) => cacheSet(...))`, runs inside that call. Its body is
    /// entered, and its calls are recorded after the other arguments and before
    /// the call that receives it, as if they ran once. The callback runs once
    /// per element, and the record carries the multiplicity of the call site,
    /// so the cost envelope counts it once. The callback of a `match` arm is
    /// entered in the same way.
    ///
    /// A call by name to a same-file function, and a function passed by name
    /// as an argument, record the module calls of that function's body at the
    /// call site (`expandNamedFunction`). A body under expansion is not
    /// expanded again. Any other nested function is not entered, and a module
    /// call that only it makes is not recorded: an imported function, an alias
    /// (`const h = g`), a function held in a `let`, and a function read from a
    /// structure. This is a residual, and the unseen-call scan still lists a
    /// failable call there.
    fn trackModuleCallUnder(
        self: *PathGenerator,
        node: NodeIndex,
        binding_key: ?u32,
        under_nullish: bool,
    ) error{OutOfMemory}!void {
        const tag = self.ir_view.getTag(node) orelse return;

        switch (tag) {
            .function_decl, .function_expr, .arrow_function => return,
            // A loop in a function body under expansion runs its body once per
            // element, so its calls carry the loop's multiplicity. The
            // handler's own loops go through `walkPaths`.
            .for_of_stmt => if (self.expanding.items.len > 0) return self.trackLoopUnder(node),
            // Look through nullish coalescing: env("X") ?? "default". The left
            // operand keeps the binding of the whole expression. The right
            // operand is a different value and takes none.
            .binary_op => {
                const bin = self.ir_view.getBinary(node) orelse return;
                if (bin.op == .nullish) {
                    try self.trackModuleCallUnder(bin.left, binding_key, true);
                    try self.trackModuleCallUnder(bin.right, null, false);
                    return;
                }
            },
            // exhaustive: every other tag falls through to the expressionChildren descent below, so no child is dropped.
            else => {},
        }

        const is_call = tag == .call;
        const callee: NodeIndex = if (is_call)
            (if (self.ir_view.getCall(node)) |call| call.callee else null_node)
        else
            null_node;
        var children = self.ir_view.expressionChildren(node);
        while (children.next()) |child| {
            if ((is_call or tag == .match_arm) and self.isFunctionNode(child)) {
                try self.trackInlineFunctionBody(child);
            } else if (is_call and child != callee and self.ir_view.getTag(child) == .identifier) {
                // A function passed by name runs inside the call that
                // receives it, as an inline callback does.
                try self.expandNamedFunction(child);
            } else {
                try self.trackModuleCallUnder(child, null, false);
            }
        }

        if (tag == .call) {
            const call = self.ir_view.getCall(node) orelse return;
            if (self.getCalleeMeta(call.callee) == null) {
                // A call by name to a same-file function runs that body here:
                // after the arguments, and with no binding key, because the
                // result of the call is not the result of an inner call.
                try self.expandNamedFunction(call.callee);
            }
            if (self.getCalleeMeta(call.callee)) |meta| {
                try self.io_seq.append(self.allocator, .{
                    .module = meta.module,
                    .func = meta.func,
                    .returns = meta.returns,
                    .ok_record = meta.ok_record,
                    .binding_key = binding_key,
                    .mult = self.currentMultiplicity(),
                    .call_node = node,
                    .absent_handled = under_nullish and isOptionalReturn(meta.returns),
                });
            }
        }
    }

    fn isFunctionNode(self: *const PathGenerator, node: NodeIndex) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        return tag == .function_expr or tag == .arrow_function;
    }

    /// Record the calls in the body of a function that is written inline as an
    /// argument of a call. A block body is walked through its statements.
    fn trackInlineFunctionBody(self: *PathGenerator, node: NodeIndex) error{OutOfMemory}!void {
        const func = self.ir_view.getFunction(node) orelse return;
        try self.trackModuleCallUnder(func.body, null, false);
    }

    /// A same-file function that a name can reach.
    const NamedFunction = union(enum) {
        /// The name has one declaration, it is a function, and nothing assigns
        /// it. `body` is the function body.
        function: NodeIndex,
        /// Anything else: two declarations share the name, a `let` holds the
        /// function, or the name is assigned. A call by this name expands
        /// nothing.
        unresolved,
    };

    /// Record the module calls of the same-file function that `ident` names,
    /// at the point where the function runs. Nothing is recorded when the name
    /// does not resolve (`namedFunctionBody`), or when the body is already
    /// under expansion, which makes a recursive function expand once.
    fn expandNamedFunction(self: *PathGenerator, ident: NodeIndex) error{OutOfMemory}!void {
        const body = try self.namedFunctionBody(ident) orelse return;
        for (self.expanding.items) |open| {
            if (open == body) return;
        }
        try self.expanding.append(self.allocator, body);
        defer _ = self.expanding.pop();
        try self.trackModuleCallUnder(body, null, false);
    }

    /// The body of the same-file function that the identifier `ident` names.
    ///
    /// The lookup is by the name of the binding, never by its slot. A
    /// reference from inside a closure is an upvalue with a different slot and
    /// scope than the declaration, and a module-level name is a global whose
    /// slot is an atom, so a slot or key lookup misses some references. The
    /// name resolves only when it is unambiguous in the whole file: one
    /// `var_decl`, `function_decl`, loop binding, or pattern binding, and no
    /// parameter, carries it. The one declaration is a `function` declaration
    /// or a `const` bound to a function, and no assignment targets the name.
    /// A name that fails any of these resolves to nothing, so its calls stay
    /// unexpanded and disclosed. An alias (`const h = g`) is a different name
    /// whose declaration holds no function, so `h()` is not expanded either.
    fn namedFunctionBody(self: *PathGenerator, ident: NodeIndex) error{OutOfMemory}!?NodeIndex {
        if (self.ir_view.getTag(ident) != .identifier) return null;
        const binding = self.ir_view.getBinding(ident) orelse return null;
        if (!self.built_named_fns) try self.buildNamedFunctions();
        const found = self.named_fns.get(binding.name_atom) orelse return null;
        return switch (found) {
            .function => |body| body,
            .unresolved => null,
        };
    }

    fn buildNamedFunctions(self: *PathGenerator) error{OutOfMemory}!void {
        self.built_named_fns = true;
        // Every declaration of a name, whether or not it holds a function.
        var binders: std.AutoHashMapUnmanaged(u16, u32) = .empty;
        defer binders.deinit(self.allocator);
        var assigned: std.AutoHashMapUnmanaged(u16, void) = .empty;
        defer assigned.deinit(self.allocator);

        for (self.ir_view.store.tags.items, 0..) |tag, idx| {
            const node: NodeIndex = @intCast(idx);
            switch (tag) {
                .var_decl, .function_decl => {
                    const vd = self.ir_view.getVarDecl(node) orelse continue;
                    try bumpBinder(self.allocator, &binders, vd.binding.name_atom);
                    const body: ?NodeIndex = if (tag == .function_decl)
                        (if (self.ir_view.getFunctionOfDecl(node)) |func| func.body else null)
                    else if (vd.kind == .@"const" and vd.init != null_node and self.isFunctionNode(vd.init))
                        (if (self.ir_view.getFunction(vd.init)) |func| func.body else null)
                    else
                        null;
                    const found = body orelse continue;
                    try self.named_fns.put(self.allocator, vd.binding.name_atom, .{ .function = found });
                },
                .for_of_stmt => {
                    const fi = self.ir_view.getForIter(node) orelse continue;
                    try bumpBinder(self.allocator, &binders, fi.binding.name_atom);
                },
                .pattern_element => {
                    const pe = self.ir_view.getPatternElem(node) orelse continue;
                    try bumpBinder(self.allocator, &binders, pe.binding.name_atom);
                },
                .identifier => {
                    // A bare parameter is an identifier of kind `argument`.
                    // Each reference counts too, which only widens the refusal.
                    const b = self.ir_view.getBinding(node) orelse continue;
                    if (b.kind == .argument) try bumpBinder(self.allocator, &binders, b.name_atom);
                },
                .assignment => {
                    const assign = self.ir_view.getAssignment(node) orelse continue;
                    if (self.ir_view.getTag(assign.target) != .identifier) continue;
                    const b = self.ir_view.getBinding(assign.target) orelse continue;
                    try assigned.put(self.allocator, b.name_atom, {});
                },
                // exhaustive: only the tags above introduce or write a binding name; every other tag is skipped on purpose.
                else => {},
            }
        }

        var it = self.named_fns.iterator();
        while (it.next()) |entry| {
            const atom = entry.key_ptr.*;
            const count = binders.get(atom) orelse 0;
            if (count != 1 or assigned.contains(atom)) entry.value_ptr.* = .unresolved;
        }
    }

    fn bumpBinder(
        allocator: std.mem.Allocator,
        binders: *std.AutoHashMapUnmanaged(u16, u32),
        atom: u16,
    ) error{OutOfMemory}!void {
        const slot = try binders.getOrPut(allocator, atom);
        if (!slot.found_existing) slot.value_ptr.* = 0;
        slot.value_ptr.* += 1;
    }

    /// The module calls of a `for...of` in a function body under expansion:
    /// the iterable once, then the body under the loop's multiplicity.
    fn trackLoopUnder(self: *PathGenerator, node: NodeIndex) error{OutOfMemory}!void {
        const fi = self.ir_view.getForIter(node) orelse return;
        try self.trackModuleCallUnder(fi.iterable, null, false);
        const bound = self.resolveLoopBound(fi.iterable, node);
        self.retired_loop_descs.ensureUnusedCapacity(self.allocator, self.loop_stack.items.len + 1) catch |err| {
            self.freeLoopBound(bound);
            return err;
        };
        self.loop_stack.append(self.allocator, .{ .bound = bound }) catch |err| {
            self.freeLoopBound(bound);
            return err;
        };
        defer {
            const frame = self.loop_stack.pop().?;
            self.retireLoopBound(frame.bound);
        }
        try self.trackModuleCallUnder(fi.body, null, false);
    }

    fn currentMultiplicity(self: *const PathGenerator) Mult {
        if (self.loop_stack.items.len == 0) return .once;

        var constant_product: u32 = 1;
        var symbolic_count: u32 = 0;
        var symbolic_source: contract_types.BoundProvenance = .{};
        var innermost_dynamic: contract_types.BoundProvenance = .{};
        var saw_unknown = false;

        for (self.loop_stack.items) |frame| {
            switch (frame.bound) {
                .constant => |count| {
                    constant_product = saturatingMulU32(constant_product, count);
                },
                .symbolic => |source| {
                    symbolic_count += 1;
                    symbolic_source = source;
                    innermost_dynamic = source;
                },
                .unknown => |source| {
                    saw_unknown = true;
                    innermost_dynamic = source;
                },
            }
        }

        if (saw_unknown or symbolic_count > 1) {
            return .{ .unbounded = innermost_dynamic };
        }
        if (symbolic_count == 1) {
            return .{ .per_source = .{
                .coefficient = constant_product,
                .source = symbolic_source,
            } };
        }
        return .{ .constant_x = constant_product };
    }

    fn saturatingMulU32(a: u32, b: u32) u32 {
        const product, const overflow = @mulWithOverflow(a, b);
        return if (overflow != 0) std.math.maxInt(u32) else product;
    }

    /// Build a canonical argument signature for the call at `call_node`.
    /// Pipe-delimited, one token per argument position:
    ///   "lit:<raw>"   - string literal that holds no `|`
    ///   "int:<raw>"   - integer literal
    ///   "bool:true"   - boolean literal
    ///   "bool:false"
    ///   "?"           - dynamic or unknown, and a string literal that holds `|`
    /// No token other than `?` is ambiguous: none holds `|`. A consumer must
    /// not treat two `?` tokens as equal, because they may hold different
    /// values.
    /// Returns an owned slice. Caller frees.
    fn computeArgSignature(self: *const PathGenerator, allocator: std.mem.Allocator, call_node: NodeIndex) !?[]const u8 {
        const tag = self.ir_view.getTag(call_node) orelse return null;
        if (tag != .call) return null;
        const call = self.ir_view.getCall(call_node) orelse return null;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);

        var j: u8 = 0;
        while (j < call.args_count) : (j += 1) {
            if (j > 0) try buf.append(allocator, '|');
            const arg_idx = self.ir_view.getListIndex(call.args_start, j);
            const arg_tag = self.ir_view.getTag(arg_idx) orelse {
                try buf.append(allocator, '?');
                continue;
            };
            switch (arg_tag) {
                .lit_string => {
                    const str_idx = self.ir_view.getStringIdx(arg_idx) orelse {
                        try buf.append(allocator, '?');
                        continue;
                    };
                    const raw = self.ir_view.getString(str_idx) orelse {
                        try buf.append(allocator, '?');
                        continue;
                    };
                    // A `|` in the raw text would make the joined encoding
                    // ambiguous, so the literal is unknown.
                    if (std.mem.findScalar(u8, raw, '|') != null) {
                        try buf.append(allocator, '?');
                        continue;
                    }
                    try buf.appendSlice(allocator, "lit:");
                    try buf.appendSlice(allocator, raw);
                },
                .lit_int => {
                    const v = self.ir_view.getIntValue(arg_idx) orelse {
                        try buf.append(allocator, '?');
                        continue;
                    };
                    try buf.print(allocator, "int:{d}", .{v});
                },
                .lit_bool => {
                    const b = self.ir_view.getBoolValue(arg_idx) orelse {
                        try buf.append(allocator, '?');
                        continue;
                    };
                    try buf.appendSlice(allocator, if (b) "bool:true" else "bool:false");
                },
                else => try buf.append(allocator, '?'),
            }
        }

        return try buf.toOwnedSlice(allocator);
    }

    // -------------------------------------------------------------------
    // Response status extraction
    // -------------------------------------------------------------------

    /// The response status of the value an exit returns, by the runtime rules
    /// of `http.zig`:
    ///
    /// - `Response.json`, `text`, `html`, and `rawJson` with fewer than two
    ///   arguments answer 200.
    /// - With an object literal as the second argument, the properties are read
    ///   in order. A `status` that is an integer literal from 100 to 599, or a
    ///   `const` that names one, answers that value. Any other `status` value
    ///   is `unknown`: the type checker refuses a literal outside the range
    ///   (ZTS203). A spread makes the status `unknown` until a literal
    ///   `status` property follows it. No `status` and no spread answers 200.
    /// - With any other second argument the status is `unknown`.
    /// - `Response.redirect(url)` answers 302. A second argument that is an
    ///   integer literal in range answers that value, and any other second
    ///   argument is `unknown`. `literal_node.zig` owns the rule.
    /// - An identifier is the body of the taken arm when it names a `const`
    ///   declared from a forked `match` and every reference to the name is a
    ///   `return` of it (`bound_arms`, `onlyReturned`).
    /// - A call by name to a same-file function takes the status of the value
    ///   that the function returns, when that `return` is its only statement
    ///   (`calledFunctionStatus`).
    /// - Any other value is `unknown`: any other identifier or call, `hole()`,
    ///   a route dispatch, a ternary. The returned value is not
    ///   resolved through any other binding, because the profile admits
    ///   property assignment and a later write would make the resolved value
    ///   wrong. Only an integer `const` is read, through the status rule.
    fn extractExprStatus(self: *PathGenerator, ret_val: NodeIndex, depth: u8) error{OutOfMemory}!ResponseStatus {
        if (ret_val == null_node) return .{ .known = 500 };
        const ret_tag = self.ir_view.getTag(ret_val) orelse return .unknown;
        if (ret_tag == .identifier) {
            // The one binding that resolves is a `const` declared from a
            // forked `match`: this path took one arm, and the name is never
            // assigned, so the value is that arm's body.
            const arm_body = self.bound_arms.get(self.bindingKey(ret_val) orelse return .unknown) orelse return .unknown;
            return self.extractExprStatus(arm_body, depth);
        }
        if (ret_tag != .call) return .unknown;
        const call = self.ir_view.getCall(ret_val) orelse return .unknown;
        const helper = self.responseHelperName(call.callee) orelse
            return self.calledFunctionStatus(call.callee, depth);
        // `generate` builds the index; without it no status resolves.
        const index = if (self.literals) |*built| built else return .unknown;
        const argument: ?NodeIndex = if (call.args_count < 2) null else self.ir_view.getListIndex(call.args_start, 1);
        const status = if (std.mem.eql(u8, helper, "redirect"))
            index.redirectStatus(self.ir_view, argument)
        else
            index.optionsStatus(self.ir_view, argument);
        return switch (status) {
            .known => |value| .{ .known = value },
            .unknown => .unknown,
        };
    }

    /// How many same-file calls `calledFunctionStatus` follows. The limit ends
    /// a recursive chain, and its result is `unknown`.
    const max_status_calls = 4;

    /// The status of a call by name to a same-file function whose only
    /// statement returns a value with a known status:
    /// `function unauthorized() { return Response.json(e, { status: 401 }); }`.
    /// A function with any other statement stays unknown, because the path
    /// that reaches its `return` is not enumerated here.
    fn calledFunctionStatus(self: *PathGenerator, callee: NodeIndex, depth: u8) error{OutOfMemory}!ResponseStatus {
        if (depth == max_status_calls) return .unknown;
        var only = try self.namedFunctionBody(callee) orelse return .unknown;
        if (self.ir_view.getTag(only) == .block) {
            const block = self.ir_view.getBlock(only) orelse return .unknown;
            if (block.stmts_count != 1) return .unknown;
            only = self.ir_view.getListIndex(block.stmts_start, 0);
        }
        if (self.ir_view.getTag(only) != .return_stmt) return .unknown;
        const value = self.ir_view.getOptValue(only) orelse return .unknown;
        return self.extractExprStatus(value, depth + 1);
    }

    // -------------------------------------------------------------------
    // Test case emission
    // -------------------------------------------------------------------

    const SolvedRequest = struct {
        method: []const u8,
        url: []const u8,
    };

    /// The method and URL that satisfy the request constraints of this path. A
    /// positive constraint names the value (the last one wins). With none, the
    /// first candidate that differs from every negative constraint is used, so
    /// the path after `if (req.method !== "POST") return 405` sends `POST` and
    /// the 405 path sends a method other than `POST`.
    fn solveRequest(self: *const PathGenerator) SolvedRequest {
        var method: ?[]const u8 = null;
        var url: ?[]const u8 = null;
        for (self.constraints.items) |c| {
            switch (c) {
                .req_method => |m| method = m,
                .req_url => |u| url = u,
                .req_method_not,
                .req_url_not,
                .stub_truthy,
                .stub_falsy,
                .result_ok,
                .result_not_ok,
                .status_is,
                => {},
            }
        }
        return .{
            .method = method orelse self.firstUnexcluded(&request_method_candidates, .method),
            .url = url orelse self.firstUnexcluded(&request_url_candidates, .url),
        };
    }

    const RequestPart = enum { method, url };

    /// The first candidate that no negative constraint of that part excludes.
    /// The candidate lists are longer than any path's negative constraints in
    /// practice; the last candidate is the fallback.
    fn firstUnexcluded(
        self: *const PathGenerator,
        candidates: []const []const u8,
        part: RequestPart,
    ) []const u8 {
        for (candidates) |candidate| {
            var excluded = false;
            for (self.constraints.items) |c| {
                const not = switch (c) {
                    .req_method_not => |m| if (part == .method) m else continue,
                    .req_url_not => |u| if (part == .url) u else continue,
                    // exhaustive: only req_method_not and req_url_not can exclude a candidate; other constraints exclude nothing.
                    else => continue,
                };
                if (std.mem.eql(u8, not, candidate)) excluded = true;
            }
            if (!excluded) return candidate;
        }
        return candidates[candidates.len - 1];
    }

    /// Emit one path as a test, unless the path is infeasible: no request and
    /// no stub can satisfy its constraints, so a test for it would expect a
    /// status that its stubs cannot produce. An infeasible path emits no test,
    /// no path cost, and no behavior, and is not counted toward `MAX_PATHS`, so
    /// it is not a truncation.
    fn emitTestCase(self: *PathGenerator, status: ResponseStatus, exit: NodeIndex) !void {
        if (self.path_count >= MAX_PATHS) return;

        // An override is keyed by the call site, not the function name: a path
        // that checks two calls to one function must stub each call by its own
        // constraint.
        var stub_overrides = std.AutoHashMapUnmanaged(NodeIndex, []const u8).empty;
        defer stub_overrides.deinit(self.allocator);
        if (!try self.solveConstraints(&stub_overrides)) return;

        self.path_count += 1;
        var name_buf: [256]u8 = undefined;
        var name_len: usize = 0;
        const prefix = std.fmt.bufPrint(name_buf[0..], "path {d}", .{self.path_count}) catch "path";
        name_len = prefix.len;

        var negated_buf: [64]u8 = undefined;
        for (self.constraints.items) |c| {
            const desc: []const u8 = switch (c) {
                .req_method => |m| m,
                .req_method_not, .req_url_not => |v| std.fmt.bufPrint(&negated_buf, "!{s}", .{v}) catch "",
                .req_url => |u| u,
                .stub_truthy => |s| s.func,
                .stub_falsy => "!falsy",
                .result_ok => "result.ok",
                .result_not_ok => "!result.ok",
                .status_is => "status",
            };
            if (desc.len > 0 and name_len + 2 + desc.len < name_buf.len) {
                name_buf[name_len] = ' ';
                name_len += 1;
                @memcpy(name_buf[name_len .. name_len + desc.len], desc);
                name_len += desc.len;
            }
        }

        const name = try self.allocator.dupe(u8, name_buf[0..name_len]);
        errdefer self.allocator.free(name);

        // Derive request properties from constraints
        var has_auth = false;

        // Build I/O stubs from constraints + tracked calls
        var io_stubs: std.ArrayList(IoStub) = .empty;
        errdefer {
            for (io_stubs.items) |stub| {
                if (stub.arg_signature) |sig| self.allocator.free(sig);
            }
            io_stubs.deinit(self.allocator);
        }
        var seq: u32 = 0;

        for (self.constraints.items) |c| {
            switch (c) {
                .stub_truthy => |info| if (std.mem.eql(u8, info.func, "parseBearer")) {
                    has_auth = true;
                },
                .req_method,
                .req_method_not,
                .req_url,
                .req_url_not,
                .stub_falsy,
                .result_ok,
                .result_not_ok,
                .status_is,
                => {},
            }
        }
        const request = self.solveRequest();
        const method = request.method;
        const url = request.url;

        // Second pass: emit I/O stubs for tracked calls on this path
        for (self.io_seq.items) |io_call| {
            const result_json = stub_overrides.get(io_call.call_node orelse null_node) orelse
                if (io_call.ok_record) okRecordStub(true) else stubValueForType(io_call.returns, true);

            {
                const arg_sig: ?[]const u8 = if (io_call.call_node) |cn|
                    self.computeArgSignature(self.allocator, cn) catch null
                else
                    null;
                errdefer if (arg_sig) |sig| self.allocator.free(sig);

                try io_stubs.append(self.allocator, .{
                    .seq = seq,
                    .module = io_call.module,
                    .func = io_call.func,
                    .result_json = result_json,
                    .call_site = io_call.call_node orelse null_node,
                    .absent_handled = io_call.absent_handled,
                    .arg_signature = arg_sig,
                });
            }
            seq += 1;
        }

        // Snapshot current constraints for fault coverage analysis
        const constraints_snapshot = try self.allocator.dupe(Constraint, self.constraints.items);
        errdefer if (constraints_snapshot.len > 0) self.allocator.free(constraints_snapshot);
        try self.snapshotPathCost();

        try self.tests.append(self.allocator, .{
            .name = name,
            .method = method,
            .url = url,
            .has_auth_header = has_auth,
            .expected_status = status,
            .io_stubs = io_stubs,
            .constraints = constraints_snapshot,
            .route_root = self.walking_route_root,
            .exit = exit,
            .after_loop = self.summarized,
            .root_function = self.walking_root_function,
        });
    }

    /// Fill `stub_overrides` with the stub that each constrained call must
    /// return, and say whether the path is feasible: whether some request and
    /// some stubs satisfy every constraint. The path is infeasible when it needs
    /// two different methods, a method it also excludes, one call to both
    /// succeed and fail, or a status that no value satisfies.
    fn solveConstraints(
        self: *PathGenerator,
        stub_overrides: *std.AutoHashMapUnmanaged(NodeIndex, []const u8),
    ) error{OutOfMemory}!bool {
        const constraints = self.constraints.items;
        for (0..constraints.len) |i| {
            if (self.conflictsWithEarlier(i)) return false;
        }

        for (constraints) |c| {
            switch (c) {
                .stub_truthy => |info| {
                    try stub_overrides.put(self.allocator, info.call_site, stubValueForType(info.returns, true));
                },
                .stub_falsy => |info| {
                    try stub_overrides.put(self.allocator, info.call_site, stubValueForType(info.returns, false));
                },
                .result_ok => |info| {
                    try stub_overrides.put(self.allocator, info.call_site, resultOrOkRecordStub(info.returns, true));
                },
                .result_not_ok => |info| {
                    try stub_overrides.put(self.allocator, info.call_site, resultOrOkRecordStub(info.returns, false));
                },
                .req_method, .req_method_not, .req_url, .req_url_not, .status_is => {},
            }
        }
        return self.applyStatusTests(stub_overrides);
    }

    /// Whether constraint `i` of the path cannot hold together with an earlier
    /// one.
    fn conflictsWithEarlier(self: *const PathGenerator, i: usize) bool {
        const c = self.constraints.items[i];
        switch (c) {
            // These conflict with no other constraint here.
            .req_url, .req_url_not, .status_is => return false,
            .req_method, .req_method_not, .stub_truthy, .stub_falsy, .result_ok, .result_not_ok => {},
        }
        for (self.constraints.items[0..i]) |earlier| {
            if (requestConflict(earlier, c)) return true;
            const a = earlier.countedSite() orelse continue;
            const b = c.countedSite() orelse continue;
            // One call site that must both succeed and fail.
            if (a.call_site != null_node and a.call_site == b.call_site and
                earlier.isFailure() != c.isFailure()) return true;
        }
        return false;
    }

    /// Whether two constraints on the request method cannot both hold: two
    /// different methods, or a method that the other constraint excludes.
    /// `req_url` stands for both `req.url` and `req.path`, which the runtime
    /// keeps distinct, so two URL constraints are never a conflict; the last
    /// one wins.
    fn requestConflict(a: Constraint, b: Constraint) bool {
        return switch (a) {
            .req_method => |x| switch (b) {
                .req_method => |y| !std.mem.eql(u8, x, y),
                .req_method_not => |y| std.mem.eql(u8, x, y),
                // exhaustive: a pair not named is not a conflict; keeping its path can only add an infeasible path, never drop a feasible one.
                else => false,
            },
            .req_method_not => |x| switch (b) {
                .req_method => |y| std.mem.eql(u8, x, y),
                // exhaustive: a pair not named is not a conflict; keeping its path can only add an infeasible path, never drop a feasible one.
                else => false,
            },
            // exhaustive: a pair not named is not a conflict; keeping its path can only add an infeasible path, never drop a feasible one.
            else => false,
        };
    }

    /// Give every call that a `status_is` constraint names the stub whose
    /// status satisfies all of its status tests and agrees with its `ok`
    /// fork, when the path has one. Returns false when some call has no
    /// satisfying status: the path cannot occur, and the caller drops it.
    fn applyStatusTests(
        self: *PathGenerator,
        stub_overrides: *std.AutoHashMapUnmanaged(NodeIndex, []const u8),
    ) error{OutOfMemory}!bool {
        for (self.constraints.items, 0..) |c, i| {
            const first = switch (c) {
                .status_is => |s| s,
                // exhaustive: only status_is constraints start a status requirement.
                else => continue,
            };
            // Handle each call once, at its first status test.
            const site = first.stub.call_site;
            var seen_before = false;
            for (self.constraints.items[0..i]) |earlier| {
                if (earlier == .status_is and earlier.status_is.stub.call_site == site) seen_before = true;
            }
            if (seen_before) continue;

            const status = try self.solveStatus(site) orelse return false;
            try stub_overrides.put(self.allocator, site, statusStub(status));
        }
        return true;
    }

    /// The status that satisfies each test of the status and of `ok` of the call
    /// at `site` on this path, or null when no status does.
    fn solveStatus(self: *const PathGenerator, site: NodeIndex) error{OutOfMemory}!?u16 {
        var requirements: std.ArrayList(status_check.Requirement) = .empty;
        defer requirements.deinit(self.allocator);
        var ok_state: ?bool = null;
        for (self.constraints.items) |c| {
            switch (c) {
                .status_is => |s| if (s.stub.call_site == site) {
                    try requirements.append(self.allocator, .{ .comparison = s.comparison, .expect = s.expect });
                },
                .result_ok => |info| if (info.call_site == site) {
                    ok_state = true;
                },
                .result_not_ok => |info| if (info.call_site == site) {
                    ok_state = false;
                },
                // exhaustive: other constraints name no status requirement for this call.
                else => {},
            }
        }
        return status_check.chooseStatus(ok_state, requirements.items);
    }

    fn snapshotPathCost(self: *PathGenerator) !void {
        var path_cost = PathCost{};
        errdefer path_cost.deinit(self.allocator);

        try path_cost.entries.ensureTotalCapacity(self.allocator, self.io_seq.items.len);
        for (self.io_seq.items) |io_call| {
            path_cost.entries.appendAssumeCapacity(.{
                .module = io_call.module,
                .mult = io_call.mult,
            });
        }
        try self.path_costs.append(self.allocator, path_cost);
    }

    // -------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------

    /// The helper name when `callee` is `Response.json`, `text`, `html`,
    /// `rawJson`, or `redirect`, and null for any other callee.
    fn responseHelperName(self: *const PathGenerator, callee: NodeIndex) ?[]const u8 {
        const tag = self.ir_view.getTag(callee) orelse return null;
        if (tag != .member_access) return null;
        const member = self.ir_view.getMember(callee) orelse return null;

        const obj_tag = self.ir_view.getTag(member.object) orelse return null;
        if (obj_tag != .identifier) return null;
        const binding = self.ir_view.getBinding(member.object) orelse return null;
        if (binding.kind != .undeclared_global) return null;
        const obj_name = self.resolveAtomName(binding.name_atom) orelse return null;
        if (!std.mem.eql(u8, obj_name, "Response")) return null;

        const method_name = self.resolveAtomName(member.property) orelse return null;
        const helpers = [_][]const u8{ "json", "text", "html", "rawJson", "redirect" };
        for (helpers) |helper| {
            if (std.mem.eql(u8, method_name, helper)) return helper;
        }
        return null;
    }

    fn isReqMemberAccess(self: *const PathGenerator, node: NodeIndex, prop: []const u8) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        if (tag != .member_access) return false;
        const member = self.ir_view.getMember(node) orelse return false;

        if (!self.isRequestParam(member.object)) return false;
        const prop_name = self.resolveAtomName(member.property) orelse return false;
        return std.mem.eql(u8, prop_name, prop);
    }

    /// The builtin export that a callee names, or null.
    pub fn getCalleeMeta(self: *const PathGenerator, callee: NodeIndex) ?FnMeta {
        return calleeMeta(self.ir_view, &self.module_fn_bindings, callee);
    }

    fn calleeMeta(
        ir_view: IrView,
        bindings: *const std.AutoHashMapUnmanaged(u16, FnMeta),
        callee: NodeIndex,
    ) ?FnMeta {
        const tag = ir_view.getTag(callee) orelse return null;
        if (tag != .identifier) return null;
        const binding = ir_view.getBinding(callee) orelse return null;
        if (binding.kind != .global and binding.kind != .undeclared_global) return null;
        return bindings.get(binding.slot);
    }

    fn resolveAtomName(self: *const PathGenerator, atom_idx: u16) ?[]const u8 {
        if (self.atoms) |table| {
            const atom: object.Atom = @fromBackingInt(@intCast(atom_idx));
            if (atom.toPredefinedName()) |name| return name;
            return table.getName(atom);
        }
        if (self.ir_view.getString(atom_idx)) |name| return name;
        const atom: object.Atom = @fromBackingInt(@intCast(atom_idx));
        return atom.toPredefinedName();
    }

    fn retireLoopBound(self: *PathGenerator, bound: LoopBound) void {
        switch (bound) {
            .constant => {},
            .symbolic => |p| if (p.desc.len > 0) self.retired_loop_descs.appendAssumeCapacity(p.desc),
            .unknown => |p| if (p.desc.len > 0) self.retired_loop_descs.appendAssumeCapacity(p.desc),
        }
    }

    fn freeLoopBound(self: *PathGenerator, bound: LoopBound) void {
        switch (bound) {
            .constant => {},
            .symbolic => |p| if (p.desc.len > 0) self.allocator.free(p.desc),
            .unknown => |p| if (p.desc.len > 0) self.allocator.free(p.desc),
        }
    }

    fn allocLoopDesc(self: *PathGenerator, comptime fmt: []const u8, args: anytype, fallback: []const u8) []const u8 {
        return self.allocator.print(fmt, args) catch
            self.allocator.dupe(u8, fallback) catch "";
    }

    // P2 SEAM
    /// P2 extends this body to discharge known-size iterables. Keep callers
    /// above this seam so later phases can edit this function in isolation.
    fn resolveLoopBound(self: *PathGenerator, iterable: NodeIndex, loop_node: NodeIndex) LoopBound {
        if (self.constantLoopBound(iterable)) |count| return .{ .constant = count };

        const loc: ir.SourceLocation = self.ir_view.getLoc(loop_node) orelse .{ .line = 0, .column = 0, .offset = 0 };
        const tag = self.ir_view.getTag(iterable) orelse {
            return .{ .unknown = .{
                .line = loc.line,
                .column = loc.column,
                .desc = self.allocLoopDesc("{s}", .{"for...of (unrecognized iterable)"}, "for...of (unrecognized iterable)"),
            } };
        };

        switch (tag) {
            // An identifier or member access names a real collection value we
            // iterate: the trip count is |that collection|, so the bound is
            // symbolic. We attach the collection's source name when it is
            // recoverable (see `iterableName`); a function-local whose name the
            // IR does not retain still yields a symbolic (named-less) bound.
            .identifier, .member_access => {
                if (self.iterableName(iterable)) |name| {
                    return .{ .symbolic = .{
                        .line = loc.line,
                        .column = loc.column,
                        .desc = self.allocLoopDesc("for...of over `{s}`", .{name}, "for...of loop"),
                    } };
                }
                return .{ .symbolic = .{
                    .line = loc.line,
                    .column = loc.column,
                    .desc = self.allocLoopDesc("{s}", .{"for...of loop"}, "for...of loop"),
                } };
            },
            // exhaustive: any other iterable kind is an unknown bound, which summarizes the loop and blocks exhaustiveness.
            else => return .{ .unknown = .{
                .line = loc.line,
                .column = loc.column,
                .desc = self.allocLoopDesc("{s}", .{"for...of (unrecognized iterable)"}, "for...of (unrecognized iterable)"),
            } },
        }
    }

    fn constantLoopBound(self: *PathGenerator, iterable: NodeIndex) ?u32 {
        const tag = self.ir_view.getTag(iterable) orelse return null;
        switch (tag) {
            .array_literal => return self.arrayLiteralCount(iterable),
            .call => {
                if (self.rangeCallCount(iterable)) |count| return count;
                if (self.sliceCallCeiling(iterable)) |count| return count;
                if (self.objectKeysLiteralCount(iterable)) |count| return count;
            },
            .identifier => if (self.sqlLimitForIdentifier(iterable)) |count| return count,
            .member_access => if (self.schemaMaxItemsForMember(iterable)) |count| return count,
            // exhaustive: any other iterable has no constant bound; the caller then uses a symbolic or unknown bound.
            else => {},
        }
        return null;
    }

    fn arrayLiteralCount(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const arr = self.ir_view.getArray(node) orelse return null;
        if (arr.has_spread) return null;
        return arr.elements_count;
    }

    fn rangeCallCount(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const call = self.ir_view.getCall(node) orelse return null;
        if (!self.isUndeclaredGlobalName(call.callee, "range")) return null;

        if (call.args_count == 1) {
            const end_node = self.ir_view.getListIndex(call.args_start, 0);
            const end = self.intLiteralValue(end_node) orelse return null;
            return nonNegativeI128ToU32(end);
        }
        if (call.args_count == 2) {
            const start_node = self.ir_view.getListIndex(call.args_start, 0);
            const end_node = self.ir_view.getListIndex(call.args_start, 1);
            const start = self.intLiteralValue(start_node) orelse return null;
            const end = self.intLiteralValue(end_node) orelse return null;
            return nonNegativeI128ToU32(@as(i128, end) - @as(i128, start));
        }
        return null;
    }

    fn sliceCallCeiling(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const call = self.ir_view.getCall(node) orelse return null;
        const member = self.memberCalleeNamed(call.callee, "slice") orelse return null;
        _ = member;
        if (call.args_count < 2) return null;

        const start_node = self.ir_view.getListIndex(call.args_start, 0);
        const end_node = self.ir_view.getListIndex(call.args_start, 1);
        const start = self.intLiteralValue(start_node) orelse return null;
        const end = self.intLiteralValue(end_node) orelse return null;
        if (start != 0 or end < 0) return null;
        return nonNegativeI128ToU32(end);
    }

    fn objectKeysLiteralCount(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const call = self.ir_view.getCall(node) orelse return null;
        const member = self.memberCalleeNamed(call.callee, "keys") orelse return null;
        if (!self.isUndeclaredGlobalName(member.object, "Object")) return null;
        if (call.args_count != 1) return null;

        const obj_node = self.ir_view.getListIndex(call.args_start, 0);
        return self.objectLiteralPropertyCount(obj_node);
    }

    fn sqlLimitForIdentifier(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const init_node = self.constInit(node) orelse return null;
        const tag = self.ir_view.getTag(init_node) orelse return null;
        if (tag != .call) return null;
        const call = self.ir_view.getCall(init_node) orelse return null;
        const meta = self.getCalleeMeta(call.callee) orelse return null;
        if (!std.mem.eql(u8, meta.module, "sql")) return null;
        if (!std.mem.eql(u8, meta.func, "sql") and !std.mem.eql(u8, meta.func, "sqlMany")) return null;
        if (call.args_count == 0) return null;

        const statement_node = self.ir_view.getListIndex(call.args_start, 0);
        const statement = self.stringLiteralValue(statement_node) orelse return null;
        return trailingLimitValue(statement);
    }

    const ValidatedField = struct {
        binding_key: u32,
        field: []const u8,
    };

    fn schemaMaxItemsForMember(self: *PathGenerator, node: NodeIndex) ?u32 {
        const access = self.validatedFieldAccess(node) orelse return null;
        const init_node = self.var_inits.get(access.binding_key) orelse return null;
        const tag = self.ir_view.getTag(init_node) orelse return null;
        if (tag != .call) return null;
        const call = self.ir_view.getCall(init_node) orelse return null;
        const meta = self.getCalleeMeta(call.callee) orelse return null;
        const validates = std.mem.eql(u8, meta.module, "validate") and
            (std.mem.eql(u8, meta.func, "validateJson") or
                std.mem.eql(u8, meta.func, "validateObject") or
                std.mem.eql(u8, meta.func, "coerceJson"));
        if (!validates) return null;
        if (call.args_count == 0) return null;

        const schema_name_node = self.ir_view.getListIndex(call.args_start, 0);
        const schema_name = self.stringLiteralValue(schema_name_node) orelse return null;
        const schema_json = self.schemaJsonLiteral(schema_name) orelse return null;
        return self.schemaFieldMaxItems(schema_json, access.field);
    }

    fn validatedFieldAccess(self: *const PathGenerator, node: NodeIndex) ?ValidatedField {
        const outer = self.ir_view.getMember(node) orelse return null;
        const field = self.resolveAtomName(outer.property) orelse return null;

        var root = outer.object;
        if (self.ir_view.getTag(root) == .member_access) {
            const inner = self.ir_view.getMember(root) orelse return null;
            const inner_prop = self.resolveAtomName(inner.property) orelse return null;
            if (!std.mem.eql(u8, inner_prop, "value")) return null;
            root = inner.object;
        }

        return .{
            .binding_key = self.bindingKey(root) orelse return null,
            .field = field,
        };
    }

    fn schemaJsonLiteral(self: *const PathGenerator, schema_name: []const u8) ?[]const u8 {
        const node_count = self.ir_view.nodeCount();
        for (0..node_count) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            const tag = self.ir_view.getTag(idx) orelse continue;
            if (tag != .call) continue;

            const call = self.ir_view.getCall(idx) orelse continue;
            const meta = self.getCalleeMeta(call.callee) orelse continue;
            if (!std.mem.eql(u8, meta.module, "validate")) continue;
            if (!std.mem.eql(u8, meta.func, "schemaCompile")) continue;
            if (call.args_count < 2) continue;

            const name_node = self.ir_view.getListIndex(call.args_start, 0);
            const found_name = self.stringLiteralValue(name_node) orelse continue;
            if (!std.mem.eql(u8, found_name, schema_name)) continue;

            const schema_node = self.ir_view.getListIndex(call.args_start, 1);
            return self.stringLiteralValue(schema_node);
        }
        return null;
    }

    fn schemaFieldMaxItems(self: *PathGenerator, schema_json: []const u8, field: []const u8) ?u32 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, schema_json, .{}) catch return null;
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            // exhaustive: a schema without an object root has no static maxItems, so the loop bound stays symbolic.
            else => return null,
        };
        const properties_val = root.get("properties") orelse return null;
        const properties = switch (properties_val) {
            .object => |obj| obj,
            // exhaustive: a schema without a properties object has no static maxItems, so the loop bound stays symbolic.
            else => return null,
        };
        const field_val = properties.get(field) orelse return null;
        const field_obj = switch (field_val) {
            .object => |obj| obj,
            // exhaustive: a schema field that is not an object has no static maxItems, so the loop bound stays symbolic.
            else => return null,
        };
        const field_type = field_obj.get("type") orelse return null;
        switch (field_type) {
            .string => |s| if (!std.mem.eql(u8, s, "array")) return null,
            // exhaustive: a field type that is not a string has no static maxItems, so the loop bound stays symbolic.
            else => return null,
        }
        const max_items = field_obj.get("maxItems") orelse return null;
        return jsonValueToU32(max_items);
    }

    fn objectLiteralPropertyCount(self: *const PathGenerator, node: NodeIndex) ?u32 {
        const tag = self.ir_view.getTag(node) orelse return null;
        if (tag != .object_literal) return null;
        const obj = self.ir_view.getObject(node) orelse return null;
        var count: u32 = 0;
        var i: u16 = 0;
        while (i < obj.properties_count) : (i += 1) {
            const prop_idx = self.ir_view.getListIndex(obj.properties_start, i);
            const prop_tag = self.ir_view.getTag(prop_idx) orelse return null;
            switch (prop_tag) {
                .object_property => count += 1,
                // exhaustive: a property kind other than a plain member makes the key count unknown, so the loop bound stays symbolic.
                else => return null,
            }
        }
        return count;
    }

    fn memberCalleeNamed(self: *const PathGenerator, callee: NodeIndex, name: []const u8) ?Node.MemberExpr {
        const tag = self.ir_view.getTag(callee) orelse return null;
        if (tag != .member_access) return null;
        const member = self.ir_view.getMember(callee) orelse return null;
        const prop_name = self.resolveAtomName(member.property) orelse return null;
        if (!std.mem.eql(u8, prop_name, name)) return null;
        return member;
    }

    fn isUndeclaredGlobalName(self: *const PathGenerator, node: NodeIndex, name: []const u8) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        if (tag != .identifier) return false;
        const binding = self.ir_view.getBinding(node) orelse return false;
        if (binding.kind != .undeclared_global) return false;
        const actual = self.resolveAtomName(binding.name_atom) orelse return false;
        return std.mem.eql(u8, actual, name);
    }

    fn intLiteralValue(self: *const PathGenerator, node: NodeIndex) ?i64 {
        const tag = self.ir_view.getTag(node) orelse return null;
        if (tag != .lit_int) return null;
        return self.ir_view.getIntValue(node) orelse return null;
    }

    fn stringLiteralValue(self: *const PathGenerator, node: NodeIndex) ?[]const u8 {
        const tag = self.ir_view.getTag(node) orelse return null;
        if (tag != .lit_string) return null;
        const str_idx = self.ir_view.getStringIdx(node) orelse return null;
        return self.ir_view.getString(str_idx);
    }

    fn nonNegativeI128ToU32(value: i128) u32 {
        if (value <= 0) return 0;
        if (value > std.math.maxInt(u32)) return std.math.maxInt(u32);
        return @intCast(value);
    }

    fn trailingLimitValue(statement: []const u8) ?u32 {
        const TokenKind = enum { none, word, digits, other };
        const Token = struct { kind: TokenKind = .none, text: []const u8 = "" };
        var prev: Token = .{};
        var last: Token = .{};

        var i: usize = 0;
        while (i < statement.len) {
            const c = statement[i];
            if (std.ascii.isWhitespace(c)) {
                i += 1;
                continue;
            }
            // Strip `-- ...` line comments.
            if (c == '-' and i + 1 < statement.len and statement[i + 1] == '-') {
                i += 2;
                while (i < statement.len and statement[i] != '\n') : (i += 1) {}
                continue;
            }
            // Strip `/* ... */` block comments; unterminated comments fail closed.
            if (c == '/' and i + 1 < statement.len and statement[i + 1] == '*') {
                i += 2;
                var closed = false;
                while (i + 1 < statement.len) : (i += 1) {
                    if (statement[i] == '*' and statement[i + 1] == '/') {
                        i += 2;
                        closed = true;
                        break;
                    }
                }
                if (!closed) return null;
                continue;
            }
            // Skip SQL single-quoted strings and double-quoted identifiers.
            if (c == '\'' or c == '"') {
                const quote = c;
                i += 1;
                var closed = false;
                while (i < statement.len) {
                    if (statement[i] == quote) {
                        if (i + 1 < statement.len and statement[i + 1] == quote) {
                            i += 2;
                            continue;
                        }
                        i += 1;
                        closed = true;
                        break;
                    }
                    i += 1;
                }
                if (!closed) return null;
                prev = last;
                last = .{ .kind = .other, .text = "" };
                continue;
            }
            if (std.ascii.isAlphabetic(c) or c == '_') {
                const start = i;
                while (i < statement.len and (std.ascii.isAlphanumeric(statement[i]) or statement[i] == '_')) : (i += 1) {}
                prev = last;
                last = .{ .kind = .word, .text = statement[start..i] };
                continue;
            }
            if (isAsciiDigit(c)) {
                const start = i;
                while (i < statement.len and isAsciiDigit(statement[i])) : (i += 1) {}
                if (i < statement.len and (std.ascii.isAlphabetic(statement[i]) or statement[i] == '_' or statement[i] == '.')) {
                    while (i < statement.len and (std.ascii.isAlphanumeric(statement[i]) or statement[i] == '_' or statement[i] == '.')) : (i += 1) {}
                    prev = last;
                    last = .{ .kind = .other, .text = statement[start..i] };
                } else {
                    prev = last;
                    last = .{ .kind = .digits, .text = statement[start..i] };
                }
                continue;
            }
            prev = last;
            last = .{ .kind = .other, .text = statement[i .. i + 1] };
            i += 1;
        }

        if (prev.kind != .word or !std.ascii.eqlIgnoreCase(prev.text, "LIMIT")) return null;
        if (last.kind != .digits) return null;
        return std.fmt.parseInt(u32, last.text, 10) catch null;
    }

    fn isAsciiDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    fn jsonValueToU32(v: std.json.Value) ?u32 {
        const max: f64 = @floatFromInt(std.math.maxInt(u32));
        return switch (v) {
            .integer => |i| if (i >= 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
            .float => |f| if (std.math.isFinite(f) and f >= 0 and f <= max) @intFromFloat(@trunc(f)) else null,
            // exhaustive: a non-numeric or out-of-range JSON value gives no bound, so the loop bound stays symbolic.
            else => null,
        };
    }

    /// Best-effort source name for a `for...of` iterable, for provenance only.
    /// Returns a BORROWED slice (atom/string table) or null when the name is
    /// not recoverable. `BindingRef.slot` is a real atom index only for
    /// global/builtin bindings; for a function-local it is a scope slot, so
    /// resolving it as an atom would yield a wrong (colliding) predefined name.
    /// For a local we instead recover the name from a request-field
    /// initializer, e.g. `const ids = req.ids`. P2 may extend this.
    fn iterableName(self: *const PathGenerator, iterable: NodeIndex) ?[]const u8 {
        const tag = self.ir_view.getTag(iterable) orelse return null;
        switch (tag) {
            .identifier => {
                const binding = self.ir_view.getBinding(iterable) orelse return null;
                if (binding.kind == .global or binding.kind == .undeclared_global) {
                    return self.resolveAtomName(binding.name_atom);
                }
                const init_node = self.constInit(iterable) orelse return null;
                return self.memberPropertyName(init_node);
            },
            .member_access => return self.memberPropertyName(iterable),
            // exhaustive: the name is provenance text only; null gives a named-less symbolic bound.
            else => return null,
        }
    }

    fn memberPropertyName(self: *const PathGenerator, node: NodeIndex) ?[]const u8 {
        const tag = self.ir_view.getTag(node) orelse return null;
        if (tag != .member_access) return null;
        const member = self.ir_view.getMember(node) orelse return null;
        return self.resolveAtomName(member.property);
    }
};

// ---------------------------------------------------------------------------
// Stub value synthesis
// ---------------------------------------------------------------------------

/// The stub for a call forked by `x.ok`. A `Result` export gets the Result
/// shape. An `ok`-record export (`fetch`) gets a response the replay reads:
/// `status` decides `ok` (replay derives it from the status, never from a stub
/// field), and `statusText`, `headers`, and `body` are the other fields
/// `runtime_http.zig` reads from a recorded fetch.
fn resultOrOkRecordStub(returns: mb.ReturnKind, ok: bool) []const u8 {
    if (returns == .result) return stubValueForType(.result, ok);
    return okRecordStub(ok);
}

/// The stubs are shared with the counterexample solver, so a witness and a
/// generated test drive an `ok`-record call with the same response.
const okRecordStub = status_check.okRecordStub;
const statusStub = status_check.statusStub;

fn stubValueForType(returns: mb.ReturnKind, truthy: bool) []const u8 {
    if (!truthy) {
        return switch (returns) {
            .optional_string, .optional_object, .optional_number => "null",
            .result => "{\"ok\":false,\"error\":\"test-error\"}",
            .boolean => "false",
            .number => "0",
            // exhaustive: the stub for any other return kind is JSON null; stubs shape generated tests and are not a reported property.
            else => "null",
        };
    }
    return switch (returns) {
        .optional_string, .string => "\"test-value\"",
        .optional_object, .object, .result_list, .result_fn => "{\"id\":\"1\"}",
        .result => "{\"ok\":true,\"value\":{}}",
        .boolean => "true",
        .number, .optional_number => "42",
        .undefined => "null",
        .unknown => "\"test-value\"",
        .dict => "{}",
        // No JSON literal denotes a Bytes; the empty octet list is the
        // closest true spelling. See counterexample.zig for why the
        // `zttp:bytes` exports do not reach this arm.
        .bytes => "[]",
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "stubValueForType truthy" {
    try std.testing.expectEqualStrings("\"test-value\"", stubValueForType(.optional_string, true));
    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":{}}", stubValueForType(.result, true));
    try std.testing.expectEqualStrings("true", stubValueForType(.boolean, true));
}

test "stubValueForType falsy" {
    try std.testing.expectEqualStrings("null", stubValueForType(.optional_string, false));
    try std.testing.expectEqualStrings("{\"ok\":false,\"error\":\"test-error\"}", stubValueForType(.result, false));
    try std.testing.expectEqualStrings("false", stubValueForType(.boolean, false));
}

test "scanImports tracks virtual module functions with binding names" {
    const allocator = std.testing.allocator;
    const source =
        \\import { env } from "zttp:env";
        \\const value = env("NAME");
    ;

    var parser = try @import("zts-engine").parser.JsParser.initAdmission(allocator, allocator, source, .compile);
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    defer parser.deinit();

    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);

    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var generator = PathGenerator.init(allocator, ir_view, &atoms, .{ .complete = &effect_facts });
    defer generator.deinit();
    try generator.scanImports();

    // Find the slot through the index rather than re-walking import_decl here:
    // this test was the last duplicate of that traversal in the file.
    var facts = try module_facts_mod.ModuleFacts.build(allocator, ir_view, &atoms, null);
    defer facts.deinit();
    var tracked_slot: ?u16 = null;
    for (facts.imports.items) |rec| {
        if (std.mem.eql(u8, rec.module_specifier, "zttp:env")) {
            tracked_slot = rec.slot;
            break;
        }
    }

    const meta = generator.module_fn_bindings.get(tracked_slot orelse return error.ExpectedTrackedSlot) orelse return error.ExpectedTrackedMeta;
    try std.testing.expectEqualStrings("env", meta.module);
    try std.testing.expectEqualStrings("env", meta.func);
    try std.testing.expectEqual(mb.ReturnKind.optional_string, meta.returns);
}

const parser_mod = @import("zts-engine").parser;
const handler_function_mod = @import("handler_function.zig");
const module_manifest_mod = @import("zts-engine").module_manifest;
const manifest_registry_mod = @import("manifest_registry.zig");
const pipeline_mod = @import("pipeline.zig");
const source_frontend_mod = @import("zts-engine").source_frontend;

const PathGeneratorFixture = struct {
    parser: parser_mod.JsParser,
    atoms: atom_table.AtomTable,
    effect_facts: *effect_inference.EffectFacts,
    generator: PathGenerator,
    /// The scan answer given to the generator, owned here.
    scan_entries: []PathGenerator.ImportScanEntry = &.{},

    fn deinit(self: *PathGeneratorFixture) void {
        std.testing.allocator.free(self.scan_entries);
        self.generator.deinit();
        self.effect_facts.deinit(std.testing.allocator);
        std.testing.allocator.destroy(self.effect_facts);
        self.parser.deinit();
        self.atoms.deinit();
    }
};

pub const TypedPathGeneratorFixture = struct {
    frontend: source_frontend_mod.DirectCheckSource = undefined,
    session: pipeline_mod.ModuleAnalysisSession = .{},
    generator: PathGenerator = undefined,

    pub fn init(
        self: *TypedPathGeneratorFixture,
        allocator: std.mem.Allocator,
        source: []const u8,
    ) !void {
        const path = "/app/path-generator.ts";
        try self.frontend.initCompileInPlace(allocator, allocator, source, path);
        errdefer self.frontend.deinit();
        const accepted = self.frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;

        var parsed = pipeline_mod.ParsedModule.fromAdmittedParser(
            &self.frontend.parser,
            accepted.root,
            accepted.atoms,
            path,
        );
        parsed.scopes = accepted.scopes;
        try self.session.initFull(allocator, parsed, .{
            .source_types = .{ .direct = path },
            .strict = true,
        });
        errdefer self.session.deinit();
        try self.session.complete();

        const resolved = try self.session.resolvedForReport();
        resolved.dropRepeatsOfTypeErrors();
        try std.testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
        try std.testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
        try std.testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);

        const handler_fn = handler_function_mod.findHandlerFunction(
            resolved.parsed.ir_view,
            resolved.parsed.root,
        ) orelse return error.HandlerNotFound;
        self.generator = PathGenerator.init(
            allocator,
            resolved.parsed.ir_view,
            resolved.parsed.atoms,
            try self.session.pathEffectFacts(),
        );
        errdefer self.generator.deinit();
        self.generator.facts = try self.session.facts();
        try self.generator.generate(handler_fn);
    }

    pub fn deinit(self: *TypedPathGeneratorFixture) void {
        self.generator.deinit();
        self.session.deinit();
        self.frontend.deinit();
    }
};

const FailNextAllocation = struct {
    child: std.mem.Allocator,
    armed: bool = true,
    allocations_before_failure: usize = 0,

    fn init(child: std.mem.Allocator) FailNextAllocation {
        return .{ .child = child };
    }

    fn allocator(self: *FailNextAllocation) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(
        context_ptr: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *FailNextAllocation = @ptrCast(@alignCast(context_ptr));
        if (self.armed) {
            if (self.allocations_before_failure > 0) {
                self.allocations_before_failure -= 1;
                return self.child.rawAlloc(len, alignment, return_address);
            }
            self.armed = false;
            return null;
        }
        return self.child.rawAlloc(len, alignment, return_address);
    }

    fn resize(
        context_ptr: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *FailNextAllocation = @ptrCast(@alignCast(context_ptr));
        return self.child.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(
        context_ptr: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *FailNextAllocation = @ptrCast(@alignCast(context_ptr));
        return self.child.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(
        context_ptr: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *FailNextAllocation = @ptrCast(@alignCast(context_ptr));
        self.child.rawFree(memory, alignment, return_address);
    }
};

fn expectGenerationFailsOnFirstAllocation(source: []const u8) !void {
    const allocator = std.testing.allocator;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);

    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;
    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var failing = FailNextAllocation.init(allocator);
    var generator = PathGenerator.init(
        failing.allocator(),
        ir_view,
        &atoms,
        .{ .complete = &effect_facts },
    );
    defer generator.deinit();

    try std.testing.expectError(error.OutOfMemory, generator.generate(handler_fn));
}

test "generate fails closed when import binding allocation fails" {
    try expectGenerationFailsOnFirstAllocation(
        \\import { env } from "zttp:env";
        \\export function handler(req) {
        \\  const value = env("NAME");
        \\  return Response.json(value);
        \\}
    );
}

test "generate fails closed when handler binding allocation fails" {
    try expectGenerationFailsOnFirstAllocation(
        \\export function handler(req) {
        \\  const method = req.method;
        \\  if (method === "POST") { return Response.json(true); }
        \\  return Response.json(false);
        \\}
    );
}

fn expectWalkFailsOnNextAllocation(source: []const u8) !void {
    const allocator = std.testing.allocator;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;
    const function = ir_view.getFunction(handler_fn) orelse return error.HandlerNotFound;
    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);

    var failing = FailNextAllocation.init(allocator);
    failing.armed = false;
    var generator = PathGenerator.init(
        failing.allocator(),
        ir_view,
        &atoms,
        .{ .complete = &effect_facts },
    );
    defer generator.deinit();
    try generator.scanImports();
    try generator.findHandlerBindings(handler_fn);
    failing.armed = true;

    try std.testing.expectError(error.OutOfMemory, generator.walkPaths(function.body));
}

test "walkPaths fails closed when local binding allocation fails" {
    try expectWalkFailsOnNextAllocation(
        \\export function handler(req) {
        \\  if (req.method === "GET") {
        \\    const local = req.url;
        \\    return Response.json(local);
        \\  }
        \\  return Response.json(false);
        \\}
    );
}

test "walkPaths fails closed when I/O sequence allocation fails" {
    try expectWalkFailsOnNextAllocation(
        \\import { env } from "zttp:env";
        \\export function handler(req) {
        \\  env("NAME");
        \\  return Response.json(true);
        \\}
    );
}

test "emitTestCase keeps argument signature allocation failure conservative" {
    const allocator = std.testing.allocator;
    const source =
        \\import { env } from "zttp:env";
        \\export function handler(req) {
        \\  env("NAME");
        \\  return Response.json(true);
        \\}
    ;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;
    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);

    var failing = FailNextAllocation.init(allocator);
    failing.armed = false;
    var generator = PathGenerator.init(
        failing.allocator(),
        ir_view,
        &atoms,
        .{ .complete = &effect_facts },
    );
    defer generator.deinit();
    try generator.scanImports();
    try generator.findHandlerBindings(handler_fn);
    // The tracker descends through an expression, so track each statement once.
    for (0..ir_view.nodeCount()) |idx| {
        if (ir_view.getTag(@intCast(idx)) != .expr_stmt) continue;
        const expr = ir_view.getOptValue(@intCast(idx)) orelse continue;
        try generator.trackModuleCall(expr, null);
    }
    try std.testing.expectEqual(@as(usize, 1), generator.io_seq.items.len);

    // The first allocation duplicates the test name; fail the signature copy
    // immediately after it so the production fallback is exercised.
    failing.allocations_before_failure = 1;
    failing.armed = true;
    try generator.emitTestCase(.{ .known = 200 }, null_node);

    try std.testing.expect(!failing.armed);
    try std.testing.expectEqual(@as(usize, 1), generator.tests.items.len);
    try std.testing.expectEqual(@as(usize, 1), generator.tests.items[0].io_stubs.items.len);
    try std.testing.expect(generator.tests.items[0].io_stubs.items[0].arg_signature == null);
}

fn generateWithAllocator(
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: *atom_table.AtomTable,
    handler_fn: NodeIndex,
    effect_facts: *const effect_inference.EffectFacts,
) !void {
    var generator = PathGenerator.init(allocator, ir_view, atoms, .{ .complete = effect_facts });
    defer generator.deinit();
    try generator.generate(handler_fn);
}

test "generate cleans every fatal allocation failure" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  for (const id of ids) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json(true);
        \\}
    ;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;
    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);

    try std.testing.checkAllAllocationFailures(
        allocator,
        generateWithAllocator,
        .{ ir_view, &atoms, handler_fn, &effect_facts },
    );
}

fn costEnvelopeWithAllocator(
    allocator: std.mem.Allocator,
    generator: *const PathGenerator,
) !void {
    var envelope = try generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
}

test "cost envelope cleans every allocation failure" {
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  for (const id of ids) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json(true);
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        costEnvelopeWithAllocator,
        .{&fixture.generator},
    );
}

fn behaviorPathsWithAllocator(
    allocator: std.mem.Allocator,
    generator: *const PathGenerator,
) !void {
    var paths = try generator.toBehaviorPaths(allocator);
    defer {
        for (paths.items) |*path| path.deinit(allocator);
        paths.deinit(allocator);
    }
}

test "behavior path conversion cleans every allocation failure" {
    const source =
        \\import { env } from "zttp:env";
        \\export function handler(req) {
        \\  const value = env("NAME");
        \\  if (value !== undefined) { return Response.json(true); }
        \\  return Response.json(false);
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        behaviorPathsWithAllocator,
        .{&fixture.generator},
    );
}

test "route roots stay internal to analysis outputs" {
    const allocator = std.testing.allocator;
    const source =
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  return Response.text("created", { status: 201 });
        \\}
        \\const routes = { "POST /probe": route };
        \\export function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var found_route_root = false;
    for (fixture.generator.getTests()) |generated| {
        if (generated.route_root and generated.expected_status.isKnown(201)) {
            found_route_root = true;
            break;
        }
    }
    try std.testing.expect(found_route_root);

    var jsonl: std.ArrayList(u8) = .empty;
    defer jsonl.deinit(allocator);
    var allocating_writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &jsonl);
    try fixture.generator.writeJsonl(&allocating_writer.writer);
    jsonl = allocating_writer.toArrayList();
    try std.testing.expect(std.mem.find(u8, jsonl.items, "\"status\":201") == null);

    var paths = try fixture.generator.toBehaviorPaths(allocator);
    defer {
        for (paths.items) |*path| path.deinit(allocator);
        paths.deinit(allocator);
    }
    for (paths.items) |path| {
        try std.testing.expect(!path.response_status.isKnown(201));
    }
}

test "a const that names the status gives that status to the exit" {
    const source =
        \\const CREATED = 201;
        \\export function handler(req) {
        \\  return Response.text("created", { status: CREATED });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    var found = false;
    for (fixture.generator.getTests()) |generated| {
        if (generated.expected_status.isKnown(201)) found = true;
    }
    try std.testing.expect(found);
}

fn generateFixture(allocator: std.mem.Allocator, source: []const u8) !PathGeneratorFixture {
    return generateFixtureScannedInternal(allocator, source, null, false);
}

fn generateLoweredFixture(allocator: std.mem.Allocator, source: []const u8) !PathGeneratorFixture {
    return generateFixtureScannedInternal(allocator, source, null, true);
}

/// One answer for the import records that name `specifier`.
const SpecifierScan = struct {
    specifier: []const u8,
    scan: PathGenerator.ImportScan,
};

/// Like `generateFixture`, and gives the generator an import scan before it
/// generates. `scans` null gives no input at all; a slice gives an entry for
/// each non-builtin record whose specifier it names, and none for the rest.
fn generateFixtureScanned(
    allocator: std.mem.Allocator,
    source: []const u8,
    scans: ?[]const SpecifierScan,
) !PathGeneratorFixture {
    return generateFixtureScannedInternal(allocator, source, scans, false);
}

fn generateFixtureScannedInternal(
    allocator: std.mem.Allocator,
    source: []const u8,
    scans: ?[]const SpecifierScan,
    lower_intrinsics: bool,
) !PathGeneratorFixture {
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    errdefer parser.deinit();

    var atoms = atom_table.AtomTable.init(allocator);
    errdefer atoms.deinit();
    parser.setAtomTable(&atoms);

    const root = try parser.parse();
    if (lower_intrinsics) {
        var pool = type_pool_mod.TypePool.init(allocator);
        defer pool.deinit(allocator);
        var env = type_env_mod.TypeEnv.init(allocator, &pool);
        defer env.deinit();
        try env.populateSourceTypes(.{ .direct = .{
            .store = &parser.type_store,
            .ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants),
            .atoms = &atoms,
            .module_path = "/app/fluent-match.ts",
        } });
        try intrinsic_lowering.validateSource(allocator, &parser, &atoms, &env);
    }
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;

    const effect_facts = try allocator.create(effect_inference.EffectFacts);
    errdefer allocator.destroy(effect_facts);
    effect_facts.* = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    errdefer effect_facts.deinit(allocator);
    var generator = PathGenerator.init(allocator, ir_view, &atoms, .{ .complete = effect_facts });
    errdefer generator.deinit();
    var entries: std.ArrayList(PathGenerator.ImportScanEntry) = .empty;
    errdefer entries.deinit(allocator);
    if (scans) |given| {
        const facts = try generator.resolveFacts();
        for (facts.imports.items) |rec| {
            for (given) |candidate| {
                if (!std.mem.eql(u8, candidate.specifier, rec.module_specifier)) continue;
                try entries.append(allocator, .{ .slot = rec.slot, .scan = candidate.scan });
            }
        }
        generator.setImportedScan(entries.items);
    }
    try generator.generate(handler_fn);

    return .{
        .parser = parser,
        .atoms = atoms,
        .effect_facts = effect_facts,
        .generator = generator,
        .scan_entries = try entries.toOwnedSlice(allocator),
    };
}

test "recursive handler gets no constant cost bound" {
    const allocator = std.testing.allocator;
    // Measured before this test existed: `zts check` on this shape reported
    // `cost_bounded PROVEN`, `Max I/O depth: 0`, and `1 (exhaustive)`. All
    // three are false. `depth` calls `sqlOne` once per level and the level
    // count comes from the request, so the module-call count is unbounded, and
    // the generator never followed the call at all. Spec 5.6: no runtime stack
    // cap may be presented as a termination proof.
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\function depth(n) {
        \\  if (n === 0) {
        \\    return 0;
        \\  }
        \\  sqlOne("row");
        \\  return depth(n - 1) + 1;
        \\}
        \\export function handler(req) {
        \\  const d = depth(req.n);
        \\  return Response.json({ d: d });
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(envelope.total.class() == .unbounded);
    try std.testing.expect(!fixture.generator.pathsExhaustive());
}

test "handler calling a recursive helper gets no constant cost bound" {
    const allocator = std.testing.allocator;
    // The recursion is one hop away, and `EffectRow.recursive` does not
    // propagate to callers by design, so this needs call-graph reachability
    // rather than the handler's own row.
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\function inner(n) {
        \\  if (n === 0) {
        \\    return 0;
        \\  }
        \\  sqlOne("row");
        \\  return inner(n - 1);
        \\}
        \\function outer(n) {
        \\  return inner(n);
        \\}
        \\export function handler(req) {
        \\  const d = outer(req.n);
        \\  return Response.json({ d: d });
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(envelope.total.class() == .unbounded);
}

test "non-recursive helper keeps its constant cost bound" {
    const allocator = std.testing.allocator;
    // The downgrade must be keyed on recursion, not on calling a helper at all.
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\function load(id) {
        \\  return id;
        \\}
        \\export function handler(req) {
        \\  sqlOne("row");
        \\  const a = load("x");
        \\  return Response.json({ a: a });
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(envelope.total.class() != .unbounded);
    try std.testing.expect(fixture.generator.pathsExhaustive());
}

test "unavailable effect facts conservatively report recursion" {
    const allocator = std.testing.allocator;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator,
        \\export function handler(req) { return Response.json(true); }
    , .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;

    var generator = PathGenerator.init(allocator, ir_view, &atoms, .unavailable);
    defer generator.deinit();
    try generator.generate(handler_fn);

    try std.testing.expectEqual(PathGenerator.Coverage.recursion, generator.coverage());
    var envelope = try generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
    try std.testing.expectEqual(contract_types.BoundClass.unbounded, envelope.total.class());
}

test "a function holder lower bound does not imply recursion" {
    const allocator = std.testing.allocator;
    var fixture = try generateFixture(allocator,
        \\function work(value) { return value; }
        \\const operations = { run: work };
        \\export function handler(req) { return Response.json(operations.run(req.id)); }
    );
    defer fixture.deinit();

    const handler_row = fixture.effect_facts.lookup("handler") orelse
        return error.FunctionNotFound;
    try std.testing.expect(handler_row.lower_bound);
    try std.testing.expectEqual(PathGenerator.Coverage.exhaustive, fixture.generator.coverage());
}

test "envelope is not exhaustive when a loop body is summarized" {
    const allocator = std.testing.allocator;
    // The generator walks a for...of body once, as a representative iteration,
    // and never enumerates the zero-iteration case. Both branches of the `if`
    // below therefore appear on the enumerated paths, but the interleavings
    // across iterations do not. That is a summary, not an enumeration, so the
    // envelope must not claim exhaustive coverage (spec gap 11).
    const source =
        \\export function handler(req) {
        \\  const items = req.items;
        \\  for (const item of items) {
        \\    if (item.ok) {
        \\      return Response.json({ ok: true });
        \\    }
        \\  }
        \\  return Response.json({ ok: false });
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(!fixture.generator.pathsExhaustive());
}

test "envelope stays exhaustive for a loop-free handler" {
    const allocator = std.testing.allocator;
    const source =
        \\export function handler(req) {
        \\  if (req.method === "GET") {
        \\    return Response.json({ ok: true });
        \\  }
        \\  return Response.json({ ok: false });
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(fixture.generator.pathsExhaustive());
}

test "a summarized loop does not make the cost total unbounded" {
    const allocator = std.testing.allocator;
    // Losing exhaustive path coverage is not losing the cost bound: the loop
    // still carries a symbolic linear bound in the collection's length. Only
    // MAX_PATHS truncation forces the total to unbounded.
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  for (const id of ids) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expect(!fixture.generator.pathsExhaustive());
    try std.testing.expect(envelope.total.class() != .unbounded);
}

test "for...of over request-derived array yields linear io multiplicity" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  sqlOne("setup");
        \\  for (const id of ids) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    // Spec gap 11: the loop body is summarized, not enumerated, so the envelope
    // cannot claim exhaustive path coverage. The cost bound below is unaffected.
    try std.testing.expect(!fixture.generator.pathsExhaustive());
    const total = envelope.total.linear;
    try std.testing.expectEqual(@as(u32, 1), total.coefficient);
    try std.testing.expectEqual(@as(u32, 1), total.base);
    try std.testing.expectEqual(@as(u32, 5), total.source.line);
    try std.testing.expectEqualStrings("for...of over `ids`", total.source.desc);
}

test "io call outside loops stays constant" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  sqlOne("setup");
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 1), envelope.total.constant);
}

test "routerMatch cost composes handler and route calls" {
    const allocator = std.testing.allocator;
    const source =
        \\import { cacheGet } from "zttp:cache";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const route_value = cacheGet("probe", "route");
        \\  return Response.json({ value: route_value });
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const handler_value = cacheGet("probe", "handler");
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.json({ value: handler_value }, { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    const cache_bound = envelope.find("cache") orelse return error.ExpectedCacheBound;
    try std.testing.expectEqual(contract_types.BoundClass.constant, cache_bound.class());
    try std.testing.expectEqual(@as(u32, 2), cache_bound.constant);
    try std.testing.expect(envelope.total.constant >= 2);
}

test "repeated routerMatch dispatch makes cost unbounded" {
    const allocator = std.testing.allocator;
    const source =
        \\import { cacheGet } from "zttp:cache";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const value = cacheGet("probe", "route");
        \\  return Response.json({ value: value });
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const first = routerMatch(routes, req);
        \\  const second = routerMatch(routes, req);
        \\  if (first === undefined) { return Response.text("not found", { status: 404 }); }
        \\  if (second === undefined) { return Response.text("not found", { status: 404 }); }
        \\  const ignored = first.handler(req);
        \\  return second.handler(req);
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.unbounded, envelope.total.class());
    try std.testing.expect(!fixture.generator.pathsExhaustive());
}

test "nested dynamic for...of degrades to unbounded" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  const names = req.names;
        \\  for (const id of ids) {
        \\    for (const name of names) {
        \\      sqlOne("row");
        \\    }
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.unbounded, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 6), envelope.total.unbounded.line);
    try std.testing.expectEqualStrings("for...of over `names`", envelope.total.unbounded.desc);
}

test "loop-aware envelope leaves generated test stubs unchanged" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  for (const id of ids) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expectEqual(@as(usize, 1), tests[0].io_stubs.items.len);

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
    try std.testing.expectEqual(contract_types.BoundClass.linear, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 1), envelope.total.linear.coefficient);
}

test "for...of over array literal discharges to constant" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req: Request): Response {
        \\  for (const id of [1, 2, 3]) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture: TypedPathGeneratorFixture = .{};
    try fixture.init(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(200));
    try std.testing.expectEqualStrings("GET", tests[0].method);
    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 3), envelope.total.constant);
}

test "range(n) literal discharges loop bound" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  for (const id of range(4)) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 4), envelope.total.constant);
}

test "slice(0, k) discharges loop bound" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const ids = req.ids;
        \\  for (const id of ids.slice(0, 2)) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 2), envelope.total.constant);
}

test "Object.keys of object literal discharges loop bound" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  for (const key of Object.keys({ a: 1, b: 2, c: 3 })) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 3), envelope.total.constant);
}

test "sql LIMIT n discharges loop over query rows" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sqlMany, sqlOne } from "zttp:sql";
        \\export function handler(req) {
        \\  const rows = sqlMany("SELECT id FROM todos ORDER BY id LIMIT 3");
        \\  for (const row of rows) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
    try std.testing.expectEqual(@as(u32, 4), envelope.total.constant);
}

test "validated field with maxItems discharges to constant ceiling" {
    const allocator = std.testing.allocator;
    const source =
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\import { sqlOne } from "zttp:sql";
        \\schemaCompile("payload", "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"maxItems\":2}}}");
        \\export function handler(req) {
        \\  const parsed = validateJson("payload", req.body);
        \\  if (!parsed.ok) { return Response.json({}, { status: 400 }); }
        \\  for (const item of parsed.value.items) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    const sql_bound = envelope.find("sql") orelse return error.ExpectedSqlBound;
    try std.testing.expectEqual(contract_types.BoundClass.constant, sql_bound.class());
    try std.testing.expectEqual(@as(u32, 2), sql_bound.constant);
    try std.testing.expectEqual(contract_types.BoundClass.constant, envelope.total.class());
}

test "validated field without maxItems stays linear" {
    const allocator = std.testing.allocator;
    const source =
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\import { sqlOne } from "zttp:sql";
        \\schemaCompile("payload", "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\"}}}");
        \\export function handler(req) {
        \\  const parsed = validateJson("payload", req.body);
        \\  if (!parsed.ok) { return Response.json({}, { status: 400 }); }
        \\  for (const item of parsed.value.items) {
        \\    sqlOne("row");
        \\  }
        \\  return Response.json({});
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);

    const sql_bound = envelope.find("sql") orelse return error.ExpectedSqlBound;
    try std.testing.expectEqual(contract_types.BoundClass.linear, sql_bound.class());
    try std.testing.expectEqual(@as(u32, 1), sql_bound.linear.coefficient);
    try std.testing.expectEqualStrings("for...of over `items`", sql_bound.linear.source.desc);
}

test "the import scan maps builtin slots to function metadata in both atom modes" {
    // Replaces the differential that proved this scan matches the pre-C1
    // implementation. Both atom modes, per C1 finding 2.
    const allocator = std.testing.allocator;

    for ([_]bool{ true, false }) |use_atoms| {
        var parser = try @import("zts-engine").parser.JsParser.initAdmission(allocator, allocator,
            \\import { env } from "zttp:env";
            \\import { sha256 } from "zttp:crypto";
            \\import { thing } from "zttp-ext:unknown";
        , .compile);
        defer parser.deinit();
        var atoms = atom_table.AtomTable.init(allocator);
        defer atoms.deinit();
        if (use_atoms) parser.setAtomTable(&atoms);
        const root = try parser.parse();
        const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);

        const atom_source: ?*atom_table.AtomTable = if (use_atoms) &atoms else null;
        var effect_facts = try effect_inference.buildEffectFacts(
            allocator,
            ir_view,
            atom_source,
            root,
            .{},
        );
        defer effect_facts.deinit(allocator);
        var gen = PathGenerator.init(
            allocator,
            ir_view,
            atom_source,
            .{ .complete = &effect_facts },
        );
        defer gen.deinit();
        try gen.scanImports();

        // Two builtins tracked, the unresolved module skipped. sha256 is the
        // case that has no generic_bindings entry, so it is only reachable
        // through the unfiltered imports collection.
        std.testing.expectEqual(@as(u32, 2), gen.module_fn_bindings.count()) catch |err| {
            std.debug.print("\natoms={}: expected 2 bindings, found {d}\n", .{ use_atoms, gen.module_fn_bindings.count() });
            return err;
        };
    }
}

test "this generator skips imports from unresolved modules" {
    // The filter difference: builtins only, unlike strict_checker and
    // effect_inference which record every import.
    const allocator = std.testing.allocator;
    var parser = try @import("zts-engine").parser.JsParser.initAdmission(allocator, allocator,
        \\import { env } from "zttp:env";
        \\import { thing } from "zttp-ext:unknown";
    , .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);

    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var gen = PathGenerator.init(allocator, ir_view, &atoms, .{ .complete = &effect_facts });
    defer gen.deinit();
    try gen.scanImports();

    try std.testing.expectEqual(@as(u32, 1), gen.module_fn_bindings.count());
    var it = gen.module_fn_bindings.iterator();
    try std.testing.expectEqualStrings("env", it.next().?.value_ptr.func);
}

test "a path that checks two calls to one function stubs each call by its own constraint" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("a failed", { status: 401 }); }
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!b.ok) { return Response.text("b failed", { status: 403 }); }
        \\  return Response.text("ok");
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);

    var checked_first_fail: usize = 0;
    var checked_second_fail: usize = 0;
    var checked_both_ok: usize = 0;
    for (tests) |test_case| {
        try std.testing.expect(test_case.io_stubs.items.len >= 1);
        const first_ok = std.mem.find(u8, test_case.io_stubs.items[0].result_json, "\"ok\":true") != null;
        switch (test_case.expected_status.knownValue() orelse return error.UnknownStatus) {
            401 => {
                // The first call fails. The second call is never reached.
                try std.testing.expectEqual(@as(usize, 1), test_case.io_stubs.items.len);
                try std.testing.expect(!first_ok);
                checked_first_fail += 1;
            },
            403 => {
                // The first call succeeds and only the second call fails.
                try std.testing.expectEqual(@as(usize, 2), test_case.io_stubs.items.len);
                try std.testing.expect(first_ok);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[1].result_json, "\"ok\":false") != null);
                checked_second_fail += 1;
            },
            200 => {
                try std.testing.expectEqual(@as(usize, 2), test_case.io_stubs.items.len);
                try std.testing.expect(first_ok);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[1].result_json, "\"ok\":true") != null);
                checked_both_ok += 1;
            },
            else => return error.UnexpectedStatus,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), checked_first_fail);
    try std.testing.expectEqual(@as(usize, 1), checked_second_fail);
    try std.testing.expectEqual(@as(usize, 1), checked_both_ok);
}

test "the scan names a failable call the walk never recorded" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function read() { return jwtVerify("t", "secret").error; }
        \\function handler(req) {
        \\  const again = read;
        \\  return Response.text(again());
        \\}
    ;

    // A call by the closure's own name is expanded (3a). The alias is not, so
    // the call inside stays unrecorded.
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const unseen = fixture.generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    try std.testing.expectEqualStrings("jwtVerify", unseen[0].func);
    try std.testing.expectEqualStrings("auth", unseen[0].module);
    try std.testing.expect(!fixture.generator.faultAnalysisComplete());
}

test "the scan lists nothing for a recorded call or a call answered by ??" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\import { env } from "zttp:env";
        \\function handler(req) {
        \\  const a = jwtVerify("t", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text(env("NAME") ?? "anon");
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
    try std.testing.expect(fixture.generator.faultAnalysisComplete());
}

test "a call to an export with no failure severity is never listed" {
    const allocator = std.testing.allocator;
    const source =
        \\import { sha256 } from "zttp:crypto";
        \\function handler(req) {
        \\  return Response.text(sha256("x"));
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
}

const sibling_import_handler =
    \\import { jwtVerify } from "zttp:auth";
    \\import { helper } from "./dep.ts";
    \\function handler(req) {
    \\  const a = jwtVerify("t", "secret");
    \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
    \\  return Response.text(helper());
    \\}
;

test "no import scan counts a relative import as one unseen call at its import line" {
    const allocator = std.testing.allocator;
    var fixture = try generateFixture(allocator, sibling_import_handler);
    defer fixture.deinit();

    const unseen = fixture.generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    const cause = unseen[0].imported orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("./dep.ts", cause.file);
    try std.testing.expectEqual(PathGenerator.BlockReason.not_scanned, cause.blocked orelse return error.TestExpectedEqual);
    // The location is the handler's import, not a node of another file.
    try std.testing.expect(unseen[0].node != null_node);
    try std.testing.expectEqual(@as(u32, 2), fixture.generator.ir_view.getLoc(unseen[0].node).?.line);
    try std.testing.expect(!fixture.generator.faultAnalysisComplete());
}

test "an import scan that omits one record leaves that record unseen" {
    const allocator = std.testing.allocator;
    const source =
        \\import { a } from "./a.ts";
        \\import { b } from "./b.ts";
        \\function handler(req) {
        \\  return Response.text(a() + b());
        \\}
    ;
    var fixture = try generateFixtureScanned(allocator, source, &.{
        .{ .specifier = "./a.ts", .scan = .clean },
    });
    defer fixture.deinit();

    const unseen = fixture.generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    try std.testing.expectEqualStrings("./b.ts", unseen[0].imported.?.file);
    try std.testing.expectEqual(PathGenerator.BlockReason.not_scanned, unseen[0].imported.?.blocked.?);
    try std.testing.expect(!fixture.generator.faultAnalysisComplete());
}

test "a clean answer for every relative import leaves the analysis complete" {
    const allocator = std.testing.allocator;
    var fixture = try generateFixtureScanned(allocator, sibling_import_handler, &.{
        .{ .specifier = "./dep.ts", .scan = .clean },
    });
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
    try std.testing.expect(fixture.generator.faultAnalysisComplete());
}

test "a handler with only builtin imports needs no import scan" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const a = jwtVerify("t", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
    try std.testing.expect(fixture.generator.faultAnalysisComplete());
}

test "a failable answer and every blocked answer each count and name their cause" {
    const allocator = std.testing.allocator;
    const reasons = [_]PathGenerator.BlockReason{ .not_relative, .unreadable, .too_deep, .partner };
    for (reasons) |reason| {
        var fixture = try generateFixtureScanned(allocator, sibling_import_handler, &.{
            .{ .specifier = "./dep.ts", .scan = .{ .blocked = .{ .file = "./deep.ts", .reason = reason } } },
        });
        defer fixture.deinit();

        const unseen = fixture.generator.unseenFailableCalls();
        try std.testing.expectEqual(@as(usize, 1), unseen.len);
        try std.testing.expectEqual(reason, unseen[0].imported.?.blocked.?);
        try std.testing.expectEqualStrings("./deep.ts", unseen[0].imported.?.file);
        try std.testing.expect(!fixture.generator.faultAnalysisComplete());
        const described = try unseen[0].describe(allocator);
        defer if (described.owned) allocator.free(described.text);
        const expected = try allocator.print("./deep.ts ({s})", .{reason.text()});
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, described.text);
    }

    var failable = try generateFixtureScanned(allocator, sibling_import_handler, &.{
        .{ .specifier = "./dep.ts", .scan = .{ .found = .{ .file = "./dep.ts", .module = "fetch", .func = "fetch" } } },
    });
    defer failable.deinit();
    const unseen = failable.generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    try std.testing.expect(unseen[0].imported.?.blocked == null);
    const described = try unseen[0].describe(allocator);
    defer if (described.owned) allocator.free(described.text);
    try std.testing.expectEqualStrings("fetch in ./dep.ts", described.text);
    try std.testing.expect(!failable.generator.faultAnalysisComplete());
}

test "a partner import is unseen even when an answer calls it clean" {
    const allocator = std.testing.allocator;
    var manifest = try module_manifest_mod.parse(allocator,
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stripe",
        \\  "backend": "native-zig",
        \\  "requiredCapabilities": ["network"],
        \\  "exports": [
        \\    { "name": "chargeCard", "effect": "write", "returns": "result" }
        \\  ]
        \\}
    );
    errdefer manifest.deinit(allocator);
    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    try registry.register(manifest);

    const source =
        \\import { chargeCard } from "zttp-ext:stripe";
        \\function handler(req) {
        \\  const r = chargeCard("x");
        \\  return Response.text("ok");
        \\}
    ;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;

    var facts = try module_facts_mod.ModuleFacts.build(allocator, ir_view, &atoms, &registry);
    defer facts.deinit();
    try std.testing.expectEqual(module_facts_mod.ImportRecord.Resolution.partner, facts.imports.items[0].resolution);

    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var generator = PathGenerator.init(allocator, ir_view, &atoms, .{ .complete = &effect_facts });
    defer generator.deinit();
    generator.facts = &facts;
    const clean = [_]PathGenerator.ImportScanEntry{.{ .slot = facts.imports.items[0].slot, .scan = .clean }};
    generator.setImportedScan(&clean);
    try generator.generate(handler_fn);

    const unseen = generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    try std.testing.expectEqual(PathGenerator.BlockReason.partner, unseen[0].imported.?.blocked.?);
    try std.testing.expectEqualStrings("zttp-ext:stripe", unseen[0].imported.?.file);
    try std.testing.expect(!generator.faultAnalysisComplete());
}

/// Parse `source` as an imported file and list what the scan core finds in it.
fn scanImportedSource(allocator: std.mem.Allocator, source: []const u8) !usize {
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    _ = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, ir_view, &atoms, null);
    defer facts.deinit();
    var sites: std.ArrayList(PathGenerator.UnseenCall) = .empty;
    defer sites.deinit(allocator);
    try PathGenerator.scanImportedFile(allocator, ir_view, null, facts.imports.items, .failable, &sites);
    return sites.items.len;
}

test "the file scan lists a failable call, a failable value use, and nothing else" {
    const allocator = std.testing.allocator;
    // An unchecked call in a helper: no walk exists, so it counts.
    try std.testing.expectEqual(@as(usize, 1), try scanImportedSource(allocator,
        \\import { fetch } from "zttp:fetch";
        \\export function enrich() {
        \\  const res = fetch("https://api.example.com/b");
        \\  return res.body;
        \\}
    ));
    // A call that a branch checks still counts: only the handler's own walk
    // can record a stub.
    try std.testing.expectEqual(@as(usize, 1), try scanImportedSource(allocator,
        \\import { jwtVerify } from "zttp:auth";
        \\export function check(t) {
        \\  const a = jwtVerify(t, "secret");
        \\  if (!a.ok) { return "no"; }
        \\  return "yes";
        \\}
    ));
    // The failable export used as a value.
    try std.testing.expectEqual(@as(usize, 1), try scanImportedSource(allocator,
        \\import { fetch } from "zttp:fetch";
        \\export const f = fetch;
    ));
    // `??` on an optional-returning export answers the absent value.
    try std.testing.expectEqual(@as(usize, 0), try scanImportedSource(allocator,
        \\import { env } from "zttp:env";
        \\export function token() { return env("API_TOKEN") ?? "none"; }
    ));
    // The same call without `??` counts.
    try std.testing.expectEqual(@as(usize, 1), try scanImportedSource(allocator,
        \\import { env } from "zttp:env";
        \\export function token() { return env("API_TOKEN"); }
    ));
    // Pure code and a severity-less export give nothing.
    try std.testing.expectEqual(@as(usize, 0), try scanImportedSource(allocator,
        \\import { sha256 } from "zttp:crypto";
        \\export function digest(s) { return sha256(s); }
    ));
}

test "a summarized path set is not a complete fault analysis" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  for (const i of range(2)) {
        \\    const a = jwtVerify("t", "secret");
        \\    if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  }
        \\  return Response.text("ok");
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
    try std.testing.expect(!fixture.generator.pathsExhaustive());
    try std.testing.expect(!fixture.generator.faultAnalysisComplete());
}

test "fetch and fetchWithRetry fork on ok" {
    const allocator = std.testing.allocator;
    const fetch_source =
        \\import { fetch } from "zttp:fetch";
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    ;
    const retry_source =
        \\import { fetchWithRetry } from "zttp:fetch";
        \\function handler(req) {
        \\  const res = fetchWithRetry("https://api.example.com/data");
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fetch_fixture = try generateFixture(allocator, fetch_source);
    defer fetch_fixture.deinit();
    var retry_fixture = try generateFixture(allocator, retry_source);
    defer retry_fixture.deinit();
    // Each export declares the `ok` record with a severity: two paths, and each
    // carries one I/O constraint on its call.
    for ([_]*PathGeneratorFixture{ &fetch_fixture, &retry_fixture }) |fixture| {
        const tests = fixture.generator.getTests();
        try std.testing.expectEqual(@as(usize, 2), tests.len);
        for (tests) |test_case| try std.testing.expectEqual(@as(usize, 1), test_case.constraints.len);
        try std.testing.expectEqual(@as(usize, 0), fixture.generator.unseenFailableCalls().len);
    }
}

test "a failing fetch path stubs a response the replay reads as a 503" {
    const allocator = std.testing.allocator;
    const source =
        \\import { fetch } from "zttp:fetch";
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const b = fetch("https://api.example.com/b");
        \\  if (!b.ok) { return Response.text("b failed", { status: 504 }); }
        \\  return Response.text("ok");
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const ok_stub = "\"status\":200";
    const failed_stub = "\"status\":503";
    var seen_502: bool = false;
    var seen_504: bool = false;
    var seen_200: bool = false;
    for (fixture.generator.getTests()) |test_case| {
        switch (test_case.expected_status.knownValue() orelse return error.UnknownStatus) {
            502 => {
                // The first fetch fails and the second is never reached.
                try std.testing.expectEqual(@as(usize, 1), test_case.io_stubs.items.len);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[0].result_json, failed_stub) != null);
                seen_502 = true;
            },
            504 => {
                // Only the second fetch fails. Each call has its own stub.
                try std.testing.expectEqual(@as(usize, 2), test_case.io_stubs.items.len);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[0].result_json, ok_stub) != null);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[1].result_json, failed_stub) != null);
                seen_504 = true;
            },
            200 => {
                try std.testing.expectEqual(@as(usize, 2), test_case.io_stubs.items.len);
                for (test_case.io_stubs.items) |stub| {
                    try std.testing.expect(std.mem.find(u8, stub.result_json, ok_stub) != null);
                }
                seen_200 = true;
            },
            else => return error.UnexpectedStatus,
        }
    }
    try std.testing.expect(seen_502 and seen_504 and seen_200);

    // The stub carries the fields the replay reads, and no Result shape.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    try fixture.generator.writeJsonl(&aw.writer);
    buf = aw.toArrayList();
    try std.testing.expect(std.mem.find(u8, buf.items, "\"statusText\":\"Service Unavailable\"") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "\"headers\":{}") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "\"error\":\"test-error\"") == null);
}

test "a Result export keeps its Result stubs beside a fetch" {
    const allocator = std.testing.allocator;
    const source =
        \\import { fetch } from "zttp:fetch";
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const res = fetch("https://api.example.com/a");
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    ;

    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    for (fixture.generator.getTests()) |test_case| {
        switch (test_case.expected_status.knownValue() orelse return error.UnknownStatus) {
            401 => try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[0].result_json, "\"ok\":false") != null),
            502 => {
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[0].result_json, "\"ok\":true") != null);
                try std.testing.expect(std.mem.find(u8, test_case.io_stubs.items[1].result_json, "\"status\":503") != null);
            },
            200 => {},
            else => return error.UnexpectedStatus,
        }
    }
}

/// Count the generated tests with `status` whose constraints are exactly
/// `kinds`, in order.
fn countPaths(tests: []const GeneratedTest, status: u16, kinds: []const std.meta.Tag(Constraint)) usize {
    var count: usize = 0;
    for (tests) |t| {
        if (!t.expected_status.isKnown(status) or t.constraints.len != kinds.len) continue;
        for (t.constraints, kinds) |c, kind| {
            if (std.meta.activeTag(c) != kind) break;
        } else count += 1;
    }
    return count;
}

test "an && fall-through keeps the case where a later conjunct is false" {
    const allocator = std.testing.allocator;
    // `req.headers["x"] === "y"` yields no constraint. The fall-through is
    // reached when the token check passes, and also when it fails and the
    // header test is false: that second path returns 200 on a failed check.
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok && req.headers["x"] === "y") {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 401, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_not_ok}));
    for (tests) |t| {
        const failed = std.mem.find(u8, t.io_stubs.items[0].result_json, "\"ok\":false") != null;
        try std.testing.expectEqual(t.constraints[0] == .result_not_ok, failed);
    }
    try std.testing.expect(fixture.generator.pathsExhaustive());
}

test "an && of two checks enumerates each short-circuit case" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req: Request): Response {
        \\  const a = jwtVerify("t1", "secret");
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!a.ok && !b.ok) { return Response.text("both failed", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture: TypedPathGeneratorFixture = .{};
    try fixture.init(allocator, source);
    defer fixture.deinit();

    // Both fail; a passes; a passes and b fails; a fails and b passes.
    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 4), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 401, &.{ .result_not_ok, .result_not_ok }));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{ .result_ok, .result_not_ok }));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{ .result_not_ok, .result_ok }));
}

test "an opaque conjunct that comes first still lets a later check fail" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (req.headers["x"] === "y" && !auth.ok) {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    // The header test is false, so the token check is never read, and the
    // token can still be bad: that path answers 200.
    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 401, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_not_ok}));
}

test "opaque conjuncts that add no constraint do not repeat a path" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.headers["x"] === "y" && req.headers["z"] === "w") {
        \\    return Response.text("both", { status: 400 });
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 2), fixture.generator.getTests().len);
}

test "an else branch is reached by every short-circuit case" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok && req.headers["x"] === "y") {
        \\    return Response.text("unauthorized", { status: 401 });
        \\  } else {
        \\    return Response.text("ok");
        \\  }
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 401, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_not_ok}));
}

test "short-circuit enumeration that passes MAX_PATHS reports truncation" {
    const allocator = std.testing.allocator;
    // Each guard doubles the paths that follow it. Twelve guards give far
    // more than MAX_PATHS, so the set must say it is not exhaustive. Each guard
    // checks its own call: a second guard on one call would need that call to
    // fail after it passed, which no path can do, and those paths are dropped.
    var source_buf: std.ArrayList(u8) = .empty;
    defer source_buf.deinit(allocator);
    try source_buf.appendSlice(allocator, "import { jwtVerify } from \"zttp:auth\";\nfunction handler(req) {\n");
    for (0..12) |i| {
        const guard = try allocator.print("  const a{d} = jwtVerify(\"t\", \"secret\");\n  if (!a{d}.ok && req.headers[\"x\"] === \"y\") {{ return Response.text(\"no\", {{ status: 401 }}); }}\n", .{ i, i });
        defer allocator.free(guard);
        try source_buf.appendSlice(allocator, guard);
    }
    try source_buf.appendSlice(allocator, "  return Response.text(\"ok\");\n}\n");
    const source = source_buf.items;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, PathGenerator.MAX_PATHS), fixture.generator.getTests().len);
    try std.testing.expect(!fixture.generator.pathsExhaustive());
    try std.testing.expectEqual(PathGenerator.Coverage.truncated, fixture.generator.coverage());
}

test "a condition nested forty levels deep reports truncation" {
    const allocator = std.testing.allocator;
    // The ways that the condition is true and false grow with each level, so
    // the set is cut and must say so. A walk that reads each operand once for
    // each side does not end on this input.
    var condition: []u8 = try allocator.dupe(u8, "req.method === \"GET\"");
    defer allocator.free(condition);
    for (0..20) |i| {
        const next = try allocator.print("(({s} || req.path === \"/a{d}\") && req.path === \"/b{d}\")", .{ condition, i, i });
        allocator.free(condition);
        condition = next;
    }
    const source = try allocator.print("function handler(req) {{\n  if ({s}) {{ return Response.text(\"a\"); }}\n  return Response.text(\"b\");\n}}\n", .{condition});
    defer allocator.free(source);
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(PathGenerator.Coverage.truncated, fixture.generator.coverage());
    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
    try std.testing.expectEqualStrings("path enumeration truncated at 256 cases of one condition", envelope.total.unbounded.desc);
}

test "forty ifs that each fork on a module call stop at MAX_PATHS" {
    const allocator = std.testing.allocator;
    // Each `if` forks the rest of the block on its own call, so forty of them
    // give 2^40 continuations. The walk stops at MAX_PATHS instead of walking
    // continuations that can emit no path. Before the stop, `zts check` on
    // this shape ran past a 60 s timeout.
    var source_buf: std.ArrayList(u8) = .empty;
    defer source_buf.deinit(allocator);
    try source_buf.appendSlice(allocator, "import { cacheSet } from \"zttp:cache\";\nfunction handler(req) {\n");
    for (0..40) |i| {
        const branch = try allocator.print("  if (req.url === \"/p{d}\") {{ cacheSet(\"ns\", \"k{d}\", \"v\"); }}\n", .{ i, i });
        defer allocator.free(branch);
        try source_buf.appendSlice(allocator, branch);
    }
    try source_buf.appendSlice(allocator, "  return Response.text(\"ok\");\n}\n");
    var fixture = try generateFixture(allocator, source_buf.items);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, PathGenerator.MAX_PATHS), fixture.generator.getTests().len);
    try std.testing.expectEqual(PathGenerator.Coverage.truncated, fixture.generator.coverage());
}

test "forty ifs before a missing return stop at the step limit" {
    const allocator = std.testing.allocator;
    // The handler has no final `return`, so the walk emits no path and never
    // reaches MAX_PATHS. Without a step limit it visits 2^40 continuations.
    var source_buf: std.ArrayList(u8) = .empty;
    defer source_buf.deinit(allocator);
    try source_buf.appendSlice(allocator, "import { cacheSet } from \"zttp:cache\";\nfunction handler(req) {\n");
    for (0..40) |i| {
        const branch = try allocator.print("  if (req.url === \"/p{d}\") {{ cacheSet(\"ns\", \"k{d}\", \"v\"); }}\n", .{ i, i });
        defer allocator.free(branch);
        try source_buf.appendSlice(allocator, branch);
    }
    try source_buf.appendSlice(allocator, "}\n");
    var fixture = try generateFixture(allocator, source_buf.items);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 0), fixture.generator.getTests().len);
    try std.testing.expectEqual(PathGenerator.Coverage.truncated, fixture.generator.coverage());
    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
    try std.testing.expectEqualStrings("path enumeration truncated at 131072 branch cases", envelope.total.unbounded.desc);
}

test "forty matches bound to names stop at MAX_PATHS" {
    const allocator = std.testing.allocator;
    // Each arm holds a module call, so each declaration forks the rest of the
    // block.
    var source_buf: std.ArrayList(u8) = .empty;
    defer source_buf.deinit(allocator);
    try source_buf.appendSlice(allocator, "import { match } from \"zttp:core\";\nimport { cacheSet } from \"zttp:cache\";\nfunction handler(req: Request): Response {\n");
    for (0..40) |i| {
        const declaration = try allocator.print("  const m{d} = match(req.url).with(\"/p{d}\", () => cacheSet(\"ns\", \"k{d}\", \"v\")).otherwise(() => true);\n", .{ i, i, i });
        defer allocator.free(declaration);
        try source_buf.appendSlice(allocator, declaration);
    }
    try source_buf.appendSlice(allocator, "  return Response.text(\"ok\");\n}\n");
    var fixture = try generateLoweredFixture(allocator, source_buf.items);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, PathGenerator.MAX_PATHS), fixture.generator.getTests().len);
    try std.testing.expectEqual(PathGenerator.Coverage.truncated, fixture.generator.coverage());
}

test "forty ifs that each test the status of one call give one path for each answer" {
    const allocator = std.testing.allocator;
    // Two tests of one status can exclude each other, so a walk that finds it
    // only at the end of a path visits 2^40 of them.
    for ([_][]const u8{ "r.status === 404", "r.status === 429 || r.status === 502" }, [_]usize{ 2, 3 }) |condition, paths| {
        var source_buf: std.ArrayList(u8) = .empty;
        defer source_buf.deinit(allocator);
        try source_buf.appendSlice(allocator, "import { cacheSet } from \"zttp:cache\";\nimport { fetch } from \"zttp:fetch\";\nfunction handler(req) {\n  const r = fetch(\"https://api.example.com/x\");\n");
        for (0..40) |i| {
            const branch = try allocator.print("  if ({s}) {{ cacheSet(\"ns\", \"k{d}\", \"v\"); }}\n", .{ condition, i });
            defer allocator.free(branch);
            try source_buf.appendSlice(allocator, branch);
        }
        try source_buf.appendSlice(allocator, "  return Response.text(\"ok\");\n}\n");
        var fixture = try generateFixture(allocator, source_buf.items);
        defer fixture.deinit();

        try std.testing.expectEqual(paths, fixture.generator.getTests().len);
        try std.testing.expectEqual(PathGenerator.Coverage.exhaustive, fixture.generator.coverage());
    }
}

test "generate cleans every fatal allocation failure through short-circuit cases" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!a.ok && !b.ok && req.headers["x"] === "y") { return Response.text("no", { status: 401 }); }
        \\  if (!a.ok && req.headers["x"] === "y") {
        \\    return Response.text("no", { status: 403 });
        \\  } else {
        \\    return Response.text("ok");
        \\  }
        \\}
    ;
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse return error.HandlerNotFound;
    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);

    try std.testing.checkAllAllocationFailures(
        allocator,
        generateWithAllocator,
        .{ ir_view, &atoms, handler_fn, &effect_facts },
    );
}

// ---------------------------------------------------------------------------
// Status comparisons on an ok-record call (R4 F3)
// ---------------------------------------------------------------------------

const status_prefix =
    \\import { fetch } from "zttp:fetch";
    \\import { jwtVerify } from "zttp:auth";
    \\
;

/// The `status` that a recorded fetch stub carries.
fn stubStatus(result_json: []const u8) !u16 {
    const key = "\"status\":";
    const at = std.mem.find(u8, result_json, key) orelse return error.NoStatus;
    var end = at + key.len;
    while (end < result_json.len and std.ascii.isDigit(result_json[end])) end += 1;
    return std.fmt.parseInt(u16, result_json[at + key.len .. end], 10);
}

fn hasFailureConstraint(t: GeneratedTest) bool {
    for (t.constraints) |c| {
        if (c.isFailure()) return true;
    }
    return false;
}

test "a status !== 200 test forks the fetch like !res.ok" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status !== 200) { return Response.json({ error: "upstream" }, { status: 502 }); }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 502, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    for (tests) |t| {
        const failed = t.expected_status.isKnown(502);
        try std.testing.expectEqual(if (failed) @as(u16, 503) else @as(u16, 200), try stubStatus(t.io_stubs.items[0].result_json));
    }
}

test "a status === 200 test forks the fetch with the success branch first" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status === 200) { return Response.json({ a: res.body }); }
        \\  return Response.json({ error: "upstream" }, { status: 502 });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 502, &.{.result_not_ok}));
}

test "a literal on the left and a negation fork the same way" {
    const sources = [_][]const u8{
        status_prefix ++
            \\function handler(req) {
            \\  const res = fetch("https://api.example.com/a");
            \\  if (200 !== res.status) { return Response.text("up", { status: 502 }); }
            \\  return Response.text("ok");
            \\}
        ,
        status_prefix ++
            \\function handler(req) {
            \\  const res = fetch("https://api.example.com/a");
            \\  if (!(res.status === 200)) { return Response.text("up", { status: 502 }); }
            \\  return Response.text("ok");
            \\}
        ,
        status_prefix ++
            \\function handler(req) {
            \\  const res = fetch("https://api.example.com/a");
            \\  if (res.status !== 200.0) { return Response.text("up", { status: 502 }); }
            \\  return Response.text("ok");
            \\}
        ,
    };
    for (sources) |source| {
        var fixture = try generateFixture(std.testing.allocator, source);
        defer fixture.deinit();
        const tests = fixture.generator.getTests();
        try std.testing.expectEqual(@as(usize, 2), tests.len);
        try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 502, &.{.result_not_ok}));
        try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    }
}

test "a status test that is not the complement of ok records no fork and takes its branch" {
    const Row = struct { expr: []const u8, cmp: status_check.Comparison };
    const rows = [_]Row{
        .{ .expr = "res.status >= 300", .cmp = .{ .op = .gte, .literal = 300, .literal_left = false } },
        .{ .expr = "res.status > 299", .cmp = .{ .op = .gt, .literal = 299, .literal_left = false } },
        .{ .expr = "res.status < 300", .cmp = .{ .op = .lt, .literal = 300, .literal_left = false } },
        .{ .expr = "res.status >= 400", .cmp = .{ .op = .gte, .literal = 400, .literal_left = false } },
        .{ .expr = "res.status === 404", .cmp = .{ .op = .eq, .literal = 404, .literal_left = false } },
        .{ .expr = "404 === res.status", .cmp = .{ .op = .eq, .literal = 404, .literal_left = true } },
        .{ .expr = "res.status !== 404", .cmp = .{ .op = .neq, .literal = 404, .literal_left = false } },
        .{ .expr = "!(res.status >= 400)", .cmp = .{ .op = .lt, .literal = 400, .literal_left = false } },
        .{ .expr = "500 <= res.status", .cmp = .{ .op = .lte, .literal = 500, .literal_left = true } },
    };
    for (rows) |row| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{
            status_prefix,
            "function handler(req) {\n  const res = fetch(\"https://api.example.com/a\");\n  if (",
            row.expr,
            ") { return Response.text(\"taken\", { status: 502 }); }\n  return Response.text(\"ok\");\n}\n",
        });
        defer std.testing.allocator.free(source);
        var fixture = try generateFixture(std.testing.allocator, source);
        defer fixture.deinit();

        const tests = fixture.generator.getTests();
        try std.testing.expectEqual(@as(usize, 2), tests.len);
        for (tests) |t| {
            // No coverage constraint: the fetch has no failure path here.
            try std.testing.expect(!hasFailureConstraint(t));
            const status = try stubStatus(t.io_stubs.items[0].result_json);
            // The 502 path is the one where the test is true.
            try std.testing.expectEqual(t.expected_status.isKnown(502), status_check.holds(row.cmp, status));
            // The stub's status decides `ok`; it must be a real status.
            try std.testing.expect(status >= 100 and status <= 599);
        }
    }
}

test "a status test before an ok test stubs each branch with a status that takes it" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status === 404) { return Response.json({ error: "missing" }, { status: 404 }); }
        \\  if (!res.ok) { return Response.json({ error: "upstream" }, { status: 502 }); }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    var seen: usize = 0;
    for (tests) |t| {
        const status = try stubStatus(t.io_stubs.items[0].result_json);
        switch (t.expected_status.knownValue() orelse return error.UnknownStatus) {
            404 => try std.testing.expectEqual(@as(u16, 404), status),
            502 => {
                try std.testing.expect(status != 404);
                try std.testing.expect(!status_check.isOkStatus(status));
                try std.testing.expect(hasFailureConstraint(t));
            },
            200 => {
                try std.testing.expect(status != 404);
                try std.testing.expect(status_check.isOkStatus(status));
            },
            else => return error.UnexpectedStatus,
        }
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
}

test "a status test under a forked status test picks a status in the failed range" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status !== 200) {
        \\    if (res.status === 404) { return Response.json({ error: "missing" }, { status: 404 }); }
        \\    return Response.json({ error: "upstream" }, { status: 502 });
        \\  }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    for (tests) |t| {
        const status = try stubStatus(t.io_stubs.items[0].result_json);
        switch (t.expected_status.knownValue() orelse return error.UnknownStatus) {
            404 => try std.testing.expectEqual(@as(u16, 404), status),
            502 => try std.testing.expectEqual(@as(u16, 503), status),
            200 => try std.testing.expectEqual(@as(u16, 200), status),
            else => return error.UnexpectedStatus,
        }
    }
}

test "a status read into a const is not a status test" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  const s = res.status;
        \\  if (s !== 200) { return Response.text("up", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| {
        try std.testing.expectEqual(@as(usize, 0), t.constraints.len);
        try std.testing.expectEqual(@as(u16, 200), try stubStatus(t.io_stubs.items[0].result_json));
    }
}

test "a status test on a call that is not an ok-record export adds no constraint" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  const plain = { status: 1 };
        \\  if (auth.status !== 200) { return Response.text("a", { status: 401 }); }
        \\  if (plain.status !== 200) { return Response.text("b", { status: 402 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    for (fixture.generator.getTests()) |t| {
        try std.testing.expectEqual(@as(usize, 0), t.constraints.len);
    }
}

test "a status test is a conjunct that composes with the short-circuit cases" {
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status !== 200 && req.headers["x"] === "y") {
        \\    return Response.json({ error: "upstream" }, { status: 502 });
        \\  }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 502, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_not_ok}));
}

test "a sibling res keeps the status fork of the fetch" {
    const source = status_prefix ++
        \\import { cacheGet } from "zttp:cache";
        \\function handler(req) {
        \\  if (req.method === "POST") {
        \\    const res = cacheGet("ns", "k") ?? "none";
        \\    return Response.json({ cached: res });
        \\  } else {
        \\    const res = fetch("https://api.example.com/a");
        \\    if (res.status !== 200) { return Response.json({ error: "upstream" }, { status: 502 }); }
        \\    return Response.json({ a: res.body });
        \\  }
        \\}
    ;
    var fixture = try generateFixture(std.testing.allocator, source);
    defer fixture.deinit();

    var forked: usize = 0;
    for (fixture.generator.getTests()) |t| {
        if (t.expected_status.isKnown(502)) {
            try std.testing.expect(hasFailureConstraint(t));
            forked += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), forked);
}

test "the canonical stubs for status 200 and 503 are the ok-record stubs" {
    try std.testing.expectEqualStrings(okRecordStub(true), statusStub(200));
    try std.testing.expectEqualStrings(okRecordStub(false), statusStub(503));
    try std.testing.expectEqual(@as(u16, 404), try stubStatus(statusStub(404)));
    try std.testing.expect(std.mem.find(u8, statusStub(404), "\"statusText\":\"Not Found\"") != null);
    try std.testing.expect(std.mem.find(u8, statusStub(302), "\"headers\":{}") != null);
    try std.testing.expect(std.mem.find(u8, statusStub(599), "\"status\":599") != null);
}

test "a direct req.method comparison constrains the request method" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.method === "POST") { return Response.text("created", { status: 201 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| {
        if (t.expected_status.isKnown(201)) {
            try std.testing.expectEqualStrings("POST", t.method);
        } else {
            try std.testing.expect(!std.mem.eql(u8, t.method, "POST"));
        }
    }
}

test "a method read into a const constrains the request method" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req: Request): Response {
        \\  const m = req.method;
        \\  if (m === "DELETE") { return Response.text("gone", { status: 204 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture: TypedPathGeneratorFixture = .{};
    try fixture.init(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(204));
    try std.testing.expectEqualStrings("DELETE", tests[0].method);
    try std.testing.expectEqualDeep(
        @as([]const Constraint, &.{.{ .req_method = "DELETE" }}),
        tests[0].constraints,
    );
    try std.testing.expect(tests[1].expected_status.isKnown(200));
    try std.testing.expectEqualStrings("GET", tests[1].method);
    try std.testing.expectEqualDeep(
        @as([]const Constraint, &.{.{ .req_method_not = "DELETE" }}),
        tests[1].constraints,
    );
}

test "a failed check behind a method conjunct sends that method on its failure path" {
    const allocator = std.testing.allocator;
    // The 401 needs both a failed token check and a POST. Before the request
    // parameter was recognized, the generated test sent a GET and could not
    // reach the 401.
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok && req.method === "POST") {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var saw_401 = false;
    for (fixture.generator.getTests()) |t| {
        if (!t.expected_status.isKnown(401)) continue;
        try std.testing.expectEqualStrings("POST", t.method);
        saw_401 = true;
    }
    try std.testing.expect(saw_401);
}

test "a !== method guard sends POST on every path after it and another method on the guard path" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  if (req.method !== "POST") { return Response.text("no", { status: 405 }); }
        \\  const r = jwtVerify("t", "s");
        \\  if (!r.ok) { return Response.text("no", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    var seen_405 = false;
    var seen_401 = false;
    var seen_200 = false;
    for (tests) |t| {
        switch (t.expected_status.knownValue() orelse return error.UnknownStatus) {
            405 => {
                seen_405 = true;
                try std.testing.expect(!std.mem.eql(u8, t.method, "POST"));
            },
            401 => {
                seen_401 = true;
                try std.testing.expectEqualStrings("POST", t.method);
            },
            200 => {
                seen_200 = true;
                try std.testing.expectEqualStrings("POST", t.method);
            },
            else => return error.UnexpectedStatus,
        }
    }
    try std.testing.expect(seen_405 and seen_401 and seen_200);
}

test "a !== GET guard sends a method other than GET on the guard path" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.method !== "GET") { return Response.text("no", { status: 405 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| {
        if (t.expected_status.isKnown(405)) {
            try std.testing.expect(!std.mem.eql(u8, t.method, "GET"));
        } else {
            try std.testing.expectEqualStrings("GET", t.method);
        }
    }
}

test "the fall-through of two method tests sends a method that is neither" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.method === "GET") { return Response.text("a", { status: 201 }); }
        \\  if (req.method === "POST") { return Response.text("b", { status: 202 }); }
        \\  return Response.text("c", { status: 203 });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    var seen_third = false;
    for (tests) |t| {
        if (!t.expected_status.isKnown(203)) continue;
        seen_third = true;
        try std.testing.expect(!std.mem.eql(u8, t.method, "GET"));
        try std.testing.expect(!std.mem.eql(u8, t.method, "POST"));
    }
    try std.testing.expect(seen_third);
}

test "a !== url guard sends a url other than the compared one" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.url !== "/") { return Response.text("no", { status: 404 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| {
        if (t.expected_status.isKnown(404)) {
            try std.testing.expect(!std.mem.eql(u8, t.url, "/"));
        } else {
            try std.testing.expectEqualStrings("/", t.url);
        }
    }
}

test "a path no status can satisfy is not emitted and is not a truncation" {
    const allocator = std.testing.allocator;
    // Past `!res.ok`, the response is ok, so no 404 can reach the then-branch of
    // the status test. The generator must not emit it with the plain success stub.
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (!res.ok) { return Response.json({ error: "upstream" }, { status: 502 }); }
        \\  if (res.status === 404) { return Response.json({ error: "gone" }, { status: 404 }); }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| try std.testing.expect(!t.expected_status.isKnown(404));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 502, &.{.result_not_ok}));
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{ .result_ok, .status_is }));
    try std.testing.expect(fixture.generator.pathsExhaustive());
    try std.testing.expectEqual(PathGenerator.Coverage.exhaustive, fixture.generator.coverage());

    var behaviors = try fixture.generator.toBehaviorPaths(allocator);
    defer {
        for (behaviors.items) |*b| b.deinit(allocator);
        behaviors.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 2), behaviors.items.len);
    for (behaviors.items) |b| try std.testing.expect(!b.response_status.isKnown(404));
}

test "two status tests that exclude each other leave no then-path" {
    const allocator = std.testing.allocator;
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (res.status === 404 && res.status === 500) { return Response.text("both", { status: 418 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expect(tests.len > 0);
    for (tests) |t| try std.testing.expect(!t.expected_status.isKnown(418));
}

test "one call that must be both ok and not ok leaves no path" {
    const allocator = std.testing.allocator;
    const source = status_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (!res.ok && res.status === 200) { return Response.text("both", { status: 418 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expect(tests.len > 0);
    for (tests) |t| try std.testing.expect(!t.expected_status.isKnown(418));
}

test "two method tests that exclude each other leave no then-path" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.method === "GET" && req.method === "POST") { return Response.text("both", { status: 418 }); }
        \\  if (req.method === "GET" && req.method !== "GET") { return Response.text("neither", { status: 419 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expect(tests.len > 0);
    for (tests) |t| {
        try std.testing.expect(!t.expected_status.isKnown(418));
        try std.testing.expect(!t.expected_status.isKnown(419));
    }
}

test "two url tests keep the last url: req.url and req.path are distinct operands" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.url === "/a" && req.path === "/b") { return Response.text("both", { status: 418 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var saw = false;
    for (fixture.generator.getTests()) |t| {
        if (!t.expected_status.isKnown(418)) continue;
        saw = true;
        try std.testing.expectEqualStrings("/b", t.url);
    }
    try std.testing.expect(saw);
}

fn costClassOf(source: []const u8) !contract_types.BoundClass {
    const allocator = std.testing.allocator;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();
    var envelope = try fixture.generator.buildCostEnvelope(allocator);
    defer envelope.deinit(allocator);
    return envelope.total.class();
}

test "cost is unbounded when the handler reaches a recursion through a function value" {
    const cases = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "p2g", .source =
        \\function wrap(o) { return o; }
        \\function down(n) { const o = { a: down }; return wrap(o).a(n); }
        \\export function handler(req) { return Response.json({ v: down(3) }); }
        },
        .{ .name = "r4", .source =
        \\function down(n) { return [n].map(down)[0]; }
        \\export function handler(req) { return Response.json({ v: down(3) }); }
        },
        .{ .name = "r1", .source =
        \\function apply(f, n) { return f(n); }
        \\function down(n) { return apply(down, n); }
        \\export function handler(req) { return Response.json({ v: down(3) }); }
        },
        .{ .name = "f3", .source =
        \\function bump(x) { return x + 1; }
        \\let cb = bump;
        \\function down(n) { return cb(n); }
        \\function arm() { cb = down; return 0; }
        \\export function handler(req) { const a = arm(); return Response.json({ v: down(3) + a }); }
        },
        .{ .name = "g1", .source =
        \\function same(n) { return n; }
        \\let slot = same;
        \\function down(items, n) { return items.map(slot)[0] ?? n; }
        \\function viaDown(x) { return down([x], x); }
        \\function arm(n) { slot = viaDown; return n; }
        \\export function handler(req) { return Response.json({ v: arm(1) + down([3], 3) }); }
        },
        .{ .name = "h4", .source =
        \\function down(n) { return [n].reduce((acc, x) => acc, down)(n); }
        \\export function handler(req) { return Response.json({ v: down(3) }); }
        },
        .{ .name = "p4", .source =
        \\function loop(f) { return f(f); }
        \\export function handler(req) { return Response.json({ v: loop((g) => loop(g)) }); }
        },
    };
    for (cases) |case| {
        const class = try costClassOf(case.source);
        if (class != .unbounded) std.debug.print("cost was bounded for {s}\n", .{case.name});
        try std.testing.expectEqual(contract_types.BoundClass.unbounded, class);
    }
}

test "cost stays bounded when no function value escapes" {
    const bounded = [_][]const u8{
        \\function fmt(x) { return String(x); }
        \\export function handler(req) {
        \\  const s = req.headers.get("x") ?? "";
        \\  const items = [1, 2, 3];
        \\  return Response.json({ a: s.trim().toLowerCase(), b: items.map(fmt) });
        \\}
        ,
        \\import { routerMatch } from "zttp:router";
        \\function getHealth(req) { return Response.text("ok"); }
        \\const routes = { "GET /health": getHealth };
        \\export function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("404");
        \\}
        ,
        \\import { andThen, mapResult, ok, unwrapOr } from "zttp:result";
        \\export function handler(req) {
        \\  const doubled = mapResult(ok(21), (n) => n * 2);
        \\  const chained = andThen(doubled, (n) => ok(n + 1));
        \\  return Response.json({ v: unwrapOr(chained, 0) });
        \\}
        ,
    };
    for (bounded) |source| {
        try std.testing.expect((try costClassOf(source)) != .unbounded);
    }
}

/// How many generated paths end with `status`.
fn countStatus(tests: []const GeneratedTest, status: u16) usize {
    var n: usize = 0;
    for (tests) |t| {
        if (t.expected_status.isKnown(status)) n += 1;
    }
    return n;
}

test "assert without an error expression fails with status 500" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert } from "zttp:core";
        \\function handler(req) {
        \\  const ok = req.method === "GET";
        \\  assert(ok);
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 500));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
}

test "assert in an unbraced branch body gets its failure path" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert } from "zttp:core";
        \\function handler(req) {
        \\  const post = req.method === "POST";
        \\  const ready = req.url === "/ready";
        \\  if (post) { assert(ready); }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 500));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
}

test "assert on a conjunction forks one failure path for each way it is false" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert } from "zttp:core";
        \\function handler(req) {
        \\  assert(req.method === "GET" && req.url === "/x");
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), countStatus(tests, 500));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
}

test "a module call in the assert condition is on both paths" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert } from "zttp:core";
        \\import { sha256 } from "zttp:crypto";
        \\function handler(req) {
        \\  assert(sha256(req.url) === req.method);
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| try std.testing.expectEqual(@as(usize, 1), t.io_stubs.items.len);
}

test "a returned match forks one path for each arm, default included" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req) {
        \\  return match(req.method)
        \\    .with("GET", () => Response.text("get"))
        \\    .with("POST", () => Response.text("post", { status: 201 }))
        \\    .otherwise(() => Response.text("other", { status: 405 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 201));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 405));
}

test "a returned ternary stays one path" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  return req.method === "GET" ? Response.text("get") : Response.text("other", { status: 405 });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 1), fixture.generator.getTests().len);
}

test "a nested returned match forks again" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req) {
        \\  return match(req.method)
        \\    .with("GET", () => match(req.url)
        \\      .with("/a", () => Response.text("a"))
        \\      .otherwise(() => Response.text("not a", { status: 404 })))
        \\    .otherwise(() => Response.text("other", { status: 405 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 404));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 405));
}

test "a module call bound before the returned match is on every arm path and an arm call on its own" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\import { sha256 } from "zttp:crypto";
        \\function handler(req) {
        \\  const digest = sha256(req.url);
        \\  return match(digest)
        \\    .with("x", () => Response.text(sha256("arm")))
        \\    .otherwise(() => Response.text("other", { status: 405 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    for (tests) |t| {
        const expected: usize = if (t.expected_status.isKnown(405)) 1 else 2;
        try std.testing.expectEqual(expected, t.io_stubs.items.len);
    }
}

test "a fluent returned match keeps one bound subject call on every path" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert, match } from "zttp:core";
        \\import { cacheGet } from "zttp:cache";
        \\function handler(req: Request): Response {
        \\  const subject = cacheGet("items", "key") ?? "";
        \\  return match(subject)
        \\    .with("hit", (): Response => Response.text("hit"))
        \\    .otherwise((): Response => Response.text("miss", { status: 405 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 200));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 405));
    try std.testing.expectEqual(@as(usize, 1), tests[0].io_stubs.items.len);
    try std.testing.expectEqual(@as(usize, 1), tests[1].io_stubs.items.len);
}

test "a bound fluent match follows callback returns and fallthrough" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const response = match(req.method)
        \\    .with("POST", (): Response | undefined => {
        \\      if (req.url === "/created") { return Response.text("created", { status: 201 }); }
        \\    })
        \\    .otherwise((): Response => Response.text("method", { status: 405 }));
        \\  return response;
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 201));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 405));
    try std.testing.expectEqual(@as(usize, 1), countStatus(tests, 500));
}

test "a callback request alias retains nested match constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  return match(req)
        \\    .with({ method: "POST" }, (selected: Request): Response =>
        \\      match(selected.url)
        \\        .with("/created", (): Response => Response.text("created", { status: 201 }))
        \\        .otherwise((): Response => Response.text("post", { status: 202 })))
        \\    .otherwise((): Response => Response.text("method", { status: 405 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(201));
    try std.testing.expectEqualStrings("POST", tests[0].method);
    try std.testing.expectEqualStrings("/created", tests[0].url);
}

test "a callback request alias retains exact record constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  return match(req)
        \\    .with({ method: "POST" }, (selected: Request): Response =>
        \\      match(selected)
        \\        .with({ url: "/created" }, (): Response => Response.text("created", { status: 201 }))
        \\        .otherwise((): Response => Response.text("post", { status: 202 })))
        \\    .otherwise((): Response => Response.text("method", { status: 405 }));
        \\}
    ;
    var fixture: TypedPathGeneratorFixture = .{};
    try fixture.init(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(201));
    try std.testing.expectEqualDeep(
        @as([]const Constraint, &.{ .{ .req_method = "POST" }, .{ .req_url = "/created" } }),
        tests[0].constraints,
    );
    try std.testing.expectEqualStrings("POST", tests[0].method);
    try std.testing.expectEqualStrings("/created", tests[0].url);
    try std.testing.expect(tests[1].expected_status.isKnown(202));
    try std.testing.expectEqualDeep(
        @as([]const Constraint, &.{ .{ .req_method = "POST" }, .{ .req_url_not = "/created" } }),
        tests[1].constraints,
    );
    try std.testing.expectEqualStrings("POST", tests[1].method);
    try std.testing.expectEqualStrings("/", tests[1].url);
    try std.testing.expect(tests[2].expected_status.isKnown(405));
    try std.testing.expectEqualDeep(
        @as([]const Constraint, &.{.{ .req_method_not = "POST" }}),
        tests[2].constraints,
    );
    try std.testing.expectEqualStrings("GET", tests[2].method);
    try std.testing.expectEqualStrings("/", tests[2].url);
}

test "a callback result alias retains result constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\import { decodeUtf8, encodeUtf8 } from "zttp:bytes";
        \\function handler(req: Request): Response {
        \\  const decoded = decodeUtf8(encodeUtf8(req.url));
        \\  return match(decoded)
        \\    .with({ ok: true }, (selected: Result<string, BytesError>): Response => {
        \\      if (selected.ok) { return Response.text(selected.value); }
        \\      return Response.text("bad", { status: 400 });
        \\    })
        \\    .otherwise((): Response => Response.text("invalid", { status: 422 }));
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 1), countPaths(tests, 200, &.{.result_ok}));
}

test "a nested callback fallthrough resumes a bound outer match" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const ignored = match(req.method)
        \\    .with("POST", (): Response | undefined =>
        \\      match(req.url)
        \\        .with("/empty", (): undefined => {})
        \\        .otherwise((): Response => Response.text("post", { status: 202 })))
        \\    .otherwise((): Response => Response.text("method", { status: 405 }));
        \\  return Response.text("done", { status: 299 });
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    try std.testing.expectEqual(@as(usize, 3), countStatus(tests, 299));
}

test "a callback assert result resumes a bound outer match" {
    const allocator = std.testing.allocator;
    const source =
        \\import { assert, match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const ignored = match(req.url)
        \\    .otherwise((selected: string): Response | undefined => {
        \\      assert(selected === "/ok");
        \\    });
        \\  return Response.text("done", { status: 299 });
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqual(@as(usize, 2), countStatus(tests, 299));
}

test "a bound callback restores outer request constraints" {
    const allocator = std.testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const ignored = match(req)
        \\    .otherwise((selected: Request): undefined => {});
        \\  if (req.url === "/after") { return Response.text("after", { status: 201 }); }
        \\  return Response.text("other", { status: 404 });
        \\}
    ;
    var fixture = try generateLoweredFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(201));
    try std.testing.expectEqualStrings("/after", tests[0].url);
}

test "a helper's module call precedes the handler's later calls on the path" {
    const allocator = std.testing.allocator;
    const source =
        \\import { cacheGet } from "zttp:cache";
        \\function load(): string | undefined { return cacheGet("ns", "one"); }
        \\function handler(req: Request): Response {
        \\  const a = load();
        \\  const b = cacheGet("ns", "z");
        \\  return Response.json({ ok: true });
        \\}
    ;
    var fixture: TypedPathGeneratorFixture = .{};
    try fixture.init(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expect(tests[0].expected_status.isKnown(200));
    try std.testing.expectEqualStrings("GET", tests[0].method);
    const stubs = tests[0].io_stubs.items;
    try std.testing.expectEqual(@as(usize, 2), stubs.len);
    try std.testing.expectEqual(@as(u32, 0), stubs[0].seq);
    try std.testing.expectEqualStrings("cache", stubs[0].module);
    try std.testing.expectEqualStrings("cacheGet", stubs[0].func);
    try std.testing.expectEqualStrings(
        "lit:ns|lit:one",
        stubs[0].arg_signature orelse return error.ExpectedArgumentSignature,
    );
    try std.testing.expectEqual(@as(u32, 1), stubs[1].seq);
    try std.testing.expectEqualStrings("cache", stubs[1].module);
    try std.testing.expectEqualStrings("cacheGet", stubs[1].func);
    try std.testing.expectEqualStrings(
        "lit:ns|lit:z",
        stubs[1].arg_signature orelse return error.ExpectedArgumentSignature,
    );
}

test "a module call in an if branch that does not return stays on the path that took it" {
    const allocator = std.testing.allocator;
    const source =
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req) {
        \\  if (req.method === "POST") {
        \\    cacheSet("ns", "one", "v");
        \\  }
        \\  return Response.json({ ok: true });
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqualStrings("path 1 POST", tests[0].name);
    try std.testing.expectEqual(@as(usize, 1), tests[0].io_stubs.items.len);
    try std.testing.expectEqualStrings("path 2 !POST", tests[1].name);
    try std.testing.expectEqual(@as(usize, 0), tests[1].io_stubs.items.len);
}

test "nested conditional return inside failure branch preserves failure constraint on fall-through" {
    const allocator = std.testing.allocator;
    const source =
        \\import { fetch } from "zttp:fetch";
        \\function handler(req) {
        \\  const res = fetch("https://example.com");
        \\  if (!res.ok) {
        \\    if (req.method === "POST") {
        \\      return Response.text("failed", { status: 502 });
        \\    }
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    const tests = fixture.generator.getTests();
    try std.testing.expectEqual(@as(usize, 3), tests.len);
    // Path 1: !res.ok && POST -> 502
    try std.testing.expect(tests[0].expected_status.isKnown(502));
    try std.testing.expectEqual(@as(usize, 2), tests[0].constraints.len);
    try std.testing.expect(tests[0].constraints[0].isFailure());
    // Path 2: !res.ok && !POST -> falls through to 200, keeping the failure constraint!
    try std.testing.expect(tests[1].expected_status.isKnown(200));
    try std.testing.expectEqual(@as(usize, 2), tests[1].constraints.len);
    try std.testing.expect(tests[1].constraints[0].isFailure());
    // Path 3: res.ok -> 200
    try std.testing.expect(tests[2].expected_status.isKnown(200));
    try std.testing.expectEqual(@as(usize, 1), tests[2].constraints.len);
    try std.testing.expect(!tests[2].constraints[0].isFailure());
}

test "nested for-of loops retire descriptors without overflowing capacity" {
    const allocator = std.testing.allocator;
    const source =
        \\import { cacheGet } from "zttp:cache";
        \\function handler(req) {
        \\  for (const a of req.a) {
        \\    for (const b of req.b) {
        \\      for (const c of req.c) {
        \\        for (const d of req.d) {
        \\          for (const e of req.e) {
        \\            cacheGet("ns", e);
        \\          }
        \\        }
        \\      }
        \\    }
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    try std.testing.expectEqual(@as(usize, 1), fixture.generator.getTests().len);
    try std.testing.expectEqual(@as(usize, 5), fixture.generator.retired_loop_descs.items.len);
}

test "trailingLimitValue strips SQL comments and ignores commented LIMIT" {
    try std.testing.expectEqual(@as(?u32, 3), PathGenerator.trailingLimitValue("SELECT id FROM todos ORDER BY id LIMIT 3"));
    try std.testing.expectEqual(@as(?u32, null), PathGenerator.trailingLimitValue("SELECT * FROM users -- LIMIT 10"));
    try std.testing.expectEqual(@as(?u32, null), PathGenerator.trailingLimitValue("SELECT * FROM users /* LIMIT 10 */"));
    try std.testing.expectEqual(@as(?u32, null), PathGenerator.trailingLimitValue("SELECT * FROM users WHERE note = 'LIMIT 10'"));
    try std.testing.expectEqual(@as(?u32, null), PathGenerator.trailingLimitValue("SELECT * FROM users /* unterminated LIMIT 10"));
    try std.testing.expectEqual(@as(?u32, 10), PathGenerator.trailingLimitValue("SELECT * FROM users LIMIT 10 -- trailing"));
    try std.testing.expectEqual(@as(?u32, 10), PathGenerator.trailingLimitValue("SELECT * FROM users LIMIT /* cap */ 10"));
}

test "nonNegativeI128ToU32 handles wide i64 range subtraction without overflow" {
    const wide = @as(i128, std.math.maxInt(i64)) - @as(i128, std.math.minInt(i64));
    try std.testing.expectEqual(std.math.maxInt(u32), PathGenerator.nonNegativeI128ToU32(wide));
    const neg = @as(i128, std.math.minInt(i64)) - @as(i128, std.math.maxInt(i64));
    try std.testing.expectEqual(@as(u32, 0), PathGenerator.nonNegativeI128ToU32(neg));
    try std.testing.expectEqual(@as(u32, 5), PathGenerator.nonNegativeI128ToU32(@as(i128, 10) - @as(i128, 5)));
}

test "writeJsonl JSON-escapes method with quotes" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req) {
        \\  if (req.method === "BAD\"METHOD") {
        \\    return Response.text("bad", { status: 400 });
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    var fixture = try generateFixture(allocator, source);
    defer fixture.deinit();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try fixture.generator.writeJsonl(&aw.writer);

    var it = std.mem.splitScalar(u8, aw.written(), '\n');
    var saw_escaped_method = false;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        if (parsed.value.object.get("method")) |m| {
            if (std.mem.eql(u8, m.string, "BAD\"METHOD")) saw_escaped_method = true;
        }
    }
    try std.testing.expect(saw_escaped_method);
}
