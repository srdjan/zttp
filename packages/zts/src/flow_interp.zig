//! Heap-aware flow evaluator: finite values and origins, field-sensitive heaps,
//! closures, recursion, native operations, request contents, persistent module
//! roots and conditional witness evidence. `flow_checker.zig` supplies the
//! facade; this evaluator establishes its verdicts.
//!
//! Semantic authority: `docs/plans/2026-10-18-flow-checker-sound-redesign-plan.md`
//! (round 3), the phase specifications P2–P6, and
//! `docs/plans/2026-10-20-flow-interp-p7-spec.md`.
//!
//! A checker with one label set per binding loses what a value
//! points at, so a write through an alias reaches nothing the reader can see.
//! This evaluator keeps three facts per value instead: the labels it carries,
//! the allocation sites it may point at (`origins`), and the function bodies it
//! may call (`callables`). A heap cell is named by an allocation site and a
//! property name, and one site stands for every object it creates, so every
//! write is a weak update: it joins with the cell and never removes a label.
//! Beside the labels, a value carries the defenses that request data passed
//! (`Defenses`), and an operation keeps or removes them at its own edge.
//!
//! Anything this phase does not model sets `cleared` on the result, which means
//! every flow property is cleared. The wrong answer for a construct owned by a
//! later phase is a proof, so the rule for each of them is to say "I could not
//! follow this" and not to guess. `tagPlan` records which phase owns each tag,
//! and its test keeps that table and the two evaluators from drifting apart.

const std = @import("std");
const engine = @import("zts-engine");
const ir = engine.parser.ir;
const object = engine.object;
const atom_table = engine.atom_table;
const mb = engine.module_binding;
const known_globals = @import("zts-base").known_globals;
const diagnostic_catalog = @import("diagnostic_catalog.zig");
const report_types = @import("flow_report.zig");
const flow_evidence = @import("flow_evidence.zig");
const counterexample = @import("counterexample.zig");
const ok_record_mod = @import("ok_record.zig");
const intrinsic_lowering = @import("intrinsic_lowering.zig");
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");
const isMutatingArrayMethod = @import("mutating_methods.zig").isMutatingArrayMethod;

const NodeIndex = ir.NodeIndex;
const NodeTag = ir.NodeTag;
const IrView = ir.IrView;
const null_node = ir.null_node;
const LabelSet = mb.LabelSet;

const packBindingKey = @import("binding_key.zig").packBindingKey;
const literal_node = @import("zts-engine").literal_node;

const tag_count = @typeInfo(NodeTag).@"enum".field_names.len;

/// The tag used for a node index that holds no tag. It matches no rule arm
/// and the plan for it is `not_produced`.
const unknown_tag: NodeTag = .program;

/// The default for `FlowInterp.max_steps`.
const default_max_steps: u32 = 100_000;

/// The deepest stack of nested callee activations. A deeper call chain fails
/// closed with `budget_limit`, because each activation holds native stack.
const max_activation_depth: usize = 64;

/// The deepest stack of nested `eval` and `exec` calls, across every activation.
const max_native_depth: u32 = 256;

const flow_value = @import("flow_value.zig");
const flow_rules = @import("flow_rules.zig");

const Error = flow_value.Error;

const SiteKind = flow_value.SiteKind;
const any_builtin = flow_value.any_builtin;
const SiteKey = flow_value.SiteKey;
const Phase = flow_value.Phase;
const watched_top = flow_value.watched_top;
const SiteVersion = flow_value.SiteVersion;
const SchemaView = flow_value.SchemaView;
const Defenses = flow_value.Defenses;
const Flow = flow_value.Flow;
const ControlSite = flow_value.ControlSite;
const smallerSite = flow_value.smallerSite;
const combineFlows = flow_value.combineFlows;
const DefenseEdge = flow_value.DefenseEdge;
const Value = flow_value.Value;
const declassifiable = flow_value.declassifiable;
const exactFor = flow_value.exactFor;
const exportYieldsSource = flow_rules.exportYieldsSource;
const joinValue = flow_value.joinValue;
const joinOpt = flow_value.joinOpt;
const withFlow = flow_value.withFlow;
const withoutDefenses = flow_value.withoutDefenses;
const unionValue = flow_value.unionValue;
const withNative = flow_value.withNative;
const Cells = flow_value.Cells;
const joinCells = flow_value.joinCells;
const weakWriteCells = flow_value.weakWriteCells;
const PathEvidence = flow_value.PathEvidence;
const samePath = flow_value.samePath;
const State = flow_value.State;
const joinStates = flow_value.joinStates;
const valueEql = flow_value.valueEql;
const optValueEql = flow_value.optValueEql;
const stateEql = flow_value.stateEql;
const heapOnly = flow_value.heapOnly;
const joinSummary = flow_value.joinSummary;
const summaryEql = flow_value.summaryEql;
const joinArgs = flow_value.joinArgs;
const argsEql = flow_value.argsEql;
const canonicalValue = flow_value.canonicalValue;
const canonicalSlice = flow_value.canonicalSlice;
const ModuleExport = flow_value.ModuleExport;
const sameExport = flow_value.sameExport;
const Summary = flow_value.Summary;

const Owner = flow_rules.Owner;
const Unresolved = flow_rules.Unresolved;
const CompletionKind = flow_rules.CompletionKind;
const Completion = flow_rules.Completion;
const FunctionResult = flow_rules.FunctionResult;
const SinkEvent = flow_rules.SinkEvent;
const HandlerReport = flow_rules.HandlerReport;
const ownerOf = flow_rules.ownerOf;
const tagPlan = flow_rules.tagPlan;
const OperationRow = flow_rules.OperationRow;
const callback_reason = flow_rules.callback_reason;
const operation_rows = flow_rules.operation_rows;
const runtime_prototype_rows = flow_rules.runtime_prototype_rows;
const refused_rows = flow_rules.refused_rows;
const namespace_names = flow_rules.namespace_names;
const callable_namespaces = flow_rules.callable_namespaces;
const containsString = @import("zts-base").json_utils.containsString;
const findRow = flow_rules.findRow;
const CallbackShape = flow_rules.CallbackShape;
const CallbackExport = flow_rules.CallbackExport;
const callback_exports = flow_rules.callback_exports;
const findCallbackExport = flow_rules.findCallbackExport;
const DefenseSource = flow_rules.DefenseSource;
const html_only = flow_rules.html_only;
const schema_only = flow_rules.schema_only;
const defense_sources = flow_rules.defense_sources;
const findDefenseSource = flow_rules.findDefenseSource;
const InputSink = flow_rules.InputSink;
const InputProperty = flow_rules.InputProperty;
const Requirement = flow_rules.Requirement;
const requirement = flow_rules.requirement;
const inputAccepted = flow_rules.inputAccepted;

const ScopeAnalyzer = engine.parser.ScopeAnalyzer;

// ---------------------------------------------------------------------------
// The evaluator
// ---------------------------------------------------------------------------

/// A property key after evaluation: a name the analysis knows, a numeric
/// literal, or a value it does not know (the key's labels then travel with the
/// access). A numeric literal reads like a dynamic key but cannot name a
/// method, because no method name is numeric.
const Key = union(enum) {
    name: u16,
    index,
    dynamic: Value,
};

/// The states that leave the body of one `for...of` through `break` and
/// `continue`.
const LoopFrame = struct {
    breaks: std.ArrayList(State) = .empty,
    continues: std.ArrayList(State) = .empty,
};

/// Where each upvalue of each function scope comes from, read from the
/// parser's scope analysis. The analyzer records for every upvalue the exact
/// declaring binding (`source_scope_id`, `source_slot`), so the table agrees
/// with the parser for a duplicate declaration in one scope and for an
/// unbraced conditional declaration, which a scan by name does not.
pub const CaptureTable = struct {
    allocator: std.mem.Allocator,
    /// `by_scope[function_scope][upvalue_slot]` is the packed key of the
    /// binding that upvalue names.
    by_scope: []const []const u32,
    /// Every source key. A binding in this set lives in a capture cell.
    captured: std.AutoHashMapUnmanaged(u32, void),

    pub fn init(allocator: std.mem.Allocator, scopes: *const ScopeAnalyzer) std.mem.Allocator.Error!CaptureTable {
        const by_scope = try allocator.alloc([]const u32, scopes.scopes.items.len);
        var built: usize = 0;
        errdefer {
            for (by_scope[0..built]) |keys| allocator.free(keys);
            allocator.free(by_scope);
        }
        var captured: std.AutoHashMapUnmanaged(u32, void) = .empty;
        errdefer captured.deinit(allocator);
        for (scopes.scopes.items, 0..) |scope, i| {
            const keys = try allocator.alloc(u32, scope.upvalues.items.len);
            by_scope[i] = keys;
            built += 1;
            for (scope.upvalues.items, keys) |upvalue, *key| {
                key.* = packBindingKey(upvalue.source_scope_id, upvalue.source_slot);
                try captured.put(allocator, key.*, {});
            }
        }
        return .{ .allocator = allocator, .by_scope = by_scope, .captured = captured };
    }

    pub fn deinit(self: *CaptureTable) void {
        for (self.by_scope) |keys| self.allocator.free(keys);
        self.allocator.free(self.by_scope);
        self.captured.deinit(self.allocator);
    }

    /// The source key of upvalue `slot` of `function_scope`, or null when the
    /// table does not know that upvalue.
    fn source(self: *const CaptureTable, function_scope: u16, slot: u16) ?u32 {
        if (function_scope >= self.by_scope.len) return null;
        const keys = self.by_scope[function_scope];
        if (slot >= keys.len) return null;
        return keys[slot];
    }

    /// The source keys of every upvalue of `function_scope`.
    fn upvalues(self: *const CaptureTable, function_scope: u16) []const u32 {
        if (function_scope >= self.by_scope.len) return &.{};
        return self.by_scope[function_scope];
    }
};

pub const ModuleId = flow_value.ModuleId;
/// One write that a request makes to state that outlives the request.
pub const PersistentWrite = flow_rules.PersistentWrite;
pub const VerifierCall = flow_rules.VerifierCall;

pub const FunctionRef = flow_rules.FunctionRef;

pub const ImportTarget = struct {
    binding_key: u32,
    target: FunctionRef,
};

/// Borrowed accepted source snapshots. The owner retains every parser, atom
/// table and capture table through the complete invocation/persistence pass.
/// IDs come from a checked finite table; paths and revisions identify modules.
pub const ModuleView = struct {
    id: ModuleId,
    path: []const u8,
    revision: [32]u8,
    root: NodeIndex,
    ir_view: IrView,
    atoms: *atom_table.AtomTable,
    captures: *const CaptureTable,
    imports: []const ImportTarget,
};

/// What the module level binds. A global read may resolve to a function in
/// `functions`, or to an imported export in `exports`. A name in `bound` is
/// declared, imported, or assigned at the module level, so it replaces a
/// builtin global of the same name.
const ModuleNames = struct {
    functions: std.AutoHashMapUnmanaged(u16, NodeIndex),
    exports: std.AutoHashMapUnmanaged(u16, ModuleExport),
    bound: std.AutoHashMapUnmanaged(u16, void),
};

/// One function body that is being analyzed for a call. `entry_*` is the
/// input of the current pass. `pending_*` joins that input with the input of
/// every recursive call made during the pass. `summary` is the result of the
/// last finished pass.
const Activation = struct {
    func: NodeIndex,
    entry_args: []const Value,
    entry: State,
    pending_args: []const Value,
    pending: State,
    summary: Summary,
    /// A recursive call read or fed this record during the current pass.
    used: bool,
};

pub const FlowInterp = struct {
    arena: std.heap.ArenaAllocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    /// Where each upvalue comes from. Without it every upvalue read is
    /// unresolved (`capture_unplaced`) and no binding is placed in a cell.
    captures: ?*const CaptureTable = null,
    completions: std.ArrayList(Completion) = .empty,
    unresolved_list: std.ArrayList(Unresolved) = .empty,
    sink_events: std.ArrayList(SinkEvent) = .empty,
    /// Writes to state that outlives the request, as the union over every
    /// handler pass of the last `analyzeHandler`. Each is unique by node,
    /// module, and stack.
    persistent_writes: std.ArrayList(PersistentWrite) = .empty,
    /// The verifier calls of the last run, unique by node and module.
    verifier_calls: std.ArrayList(VerifierCall) = .empty,
    /// The entry state of the handler pass that runs now. It is set only
    /// while `analyzePersistentHandler` runs a request pass, and nothing is
    /// recorded while it is null: module initialization and the other roots
    /// run with it null.
    pass_entry: ?*const State = null,
    /// The part of the run that allocates now.
    phase: Phase = .initialization,
    /// The enclosing loops, innermost last. A `break` or `continue` acts on the
    /// last one. The parser clears the loop flag at each function boundary, so
    /// neither crosses into a nested function. A call gives the callee an empty
    /// stack and restores this one afterwards.
    loop_frames: std.ArrayList(LoopFrame) = .empty,
    /// The pending work of every active `eval`, the innermost on top.
    eval_frames: std.ArrayList(EvalFrame) = .empty,
    /// The function bodies being analyzed for a call, innermost last.
    activations: std.ArrayList(Activation) = .empty,
    /// The module-level names, by atom. Built on first use.
    module_names: ?ModuleNames = null,
    modules: []const ModuleView = &.{},
    initialization_order: []const ModuleId = &.{},
    modules_complete: bool = true,
    /// Env names the policy lists in `env.public`, borrowed. An `env("NAME")`
    /// with a literal name is `config` only if the name is here; empty means
    /// every literal name keeps the declared `secret` label.
    env_public: []const []const u8 = &.{},
    active_module: ModuleId = 0,
    module_offsets: []NodeIndex = &.{},
    module_name_cache: []?ModuleNames = &.{},
    /// The `const` initializers of each module, built on first use, by the IR
    /// store of the module. The arena owns them.
    literal_indexes: std.AutoHashMapUnmanaged(*const ir.IRStore, literal_node.Index) = .empty,
    root_callsite: ?NodeIndex = null,
    root_entry_node: NodeIndex = 0,
    current_call_node: NodeIndex = 0,
    allocation_context: NodeIndex = 0,
    observed_sources: LabelSet = .empty,
    persistent_globals: bool = false,
    max_persistence_passes: u32 = 64,
    /// The pass cap of one loop. It is a fail-closed exit and not the
    /// termination argument: the loop head only grows over finite components.
    /// A value below 1 is treated as 1.
    max_loop_passes: u32 = 256,
    /// The pass cap of one recursive function, with the same meaning. A value
    /// below 1 is treated as 1.
    max_recursion_passes: u32 = 64,
    /// The cap on `eval` and `exec` visits for one root analysis, across every
    /// call and pass. It is fail-closed: reaching it clears the result.
    max_steps: u32 = default_max_steps,
    /// The visits counted so far in the current root analysis.
    steps: u32 = 0,
    /// The `eval` and `exec` calls on the native stack now.
    native_depth: u32 = 0,
    /// The most passes any recursive function needed in the last analysis.
    recursion_passes_peak: u32 = 0,
    /// How often each tag reached `eval`, `exec`, or a parent rule that reads
    /// it through an accessor. The census test reads this to prove that its
    /// corpus reached every handled tag. It counts across calls.
    visits: [tag_count]u32 = @splat(0),

    pub fn init(allocator: std.mem.Allocator, ir_view: IrView, atoms: ?*atom_table.AtomTable) FlowInterp {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .ir_view = ir_view,
            .atoms = atoms,
        };
    }

    pub fn deinit(self: *FlowInterp) void {
        self.arena.deinit();
    }

    fn mem(self: *FlowInterp) std.mem.Allocator {
        return self.arena.allocator();
    }

    const SourceContext = struct {
        id: ModuleId,
        view: IrView,
        atoms: ?*atom_table.AtomTable,
        captures: ?*const CaptureTable,
        names: ?ModuleNames,
    };

    fn enterModule(self: *FlowInterp, id: ModuleId) SourceContext {
        const saved: SourceContext = .{ .id = self.active_module, .view = self.ir_view, .atoms = self.atoms, .captures = self.captures, .names = self.module_names };
        if (self.modules.len == 0) return saved;
        const source = self.modules[id];
        self.active_module = id;
        self.ir_view = source.ir_view;
        self.atoms = source.atoms;
        self.captures = source.captures;
        self.module_names = self.module_name_cache[id];
        return saved;
    }

    fn leaveModule(self: *FlowInterp, saved: SourceContext) void {
        if (self.module_name_cache.len != 0) self.module_name_cache[self.active_module] = self.module_names;
        self.active_module = saved.id;
        self.ir_view = saved.view;
        self.atoms = saved.atoms;
        self.captures = saved.captures;
        self.module_names = saved.names;
    }

    fn prepareModules(self: *FlowInterp, root_func: NodeIndex) Error!bool {
        if (self.modules.len == 0) return true;
        if (self.modules.len > std.math.maxInt(ModuleId) or self.initialization_order.len != self.modules.len) {
            try self.record(root_func, .function_expr, .module_graph_gap);
            return false;
        }
        self.module_offsets = try self.mem().alloc(NodeIndex, self.modules.len);
        self.module_name_cache = try self.mem().alloc(?ModuleNames, self.modules.len);
        @memset(self.module_name_cache, null);
        var next: u64 = 0;
        for (self.modules, 0..) |source, id| {
            if (source.id != id or next + source.ir_view.nodeCount() >= null_node) {
                try self.record(root_func, .function_expr, .module_graph_gap);
                return false;
            }
            self.module_offsets[id] = @intCast(next);
            next += source.ir_view.nodeCount();
        }
        const initialized = try self.mem().alloc(bool, self.modules.len);
        @memset(initialized, false);
        for (self.initialization_order) |id| {
            if (id >= self.modules.len or initialized[id]) {
                try self.record(root_func, .function_expr, .module_graph_gap);
                return false;
            }
            initialized[id] = true;
        }
        if (!self.modules_complete) try self.record(root_func, .function_expr, .module_graph_gap);
        return true;
    }

    fn functionHandle(self: *const FlowInterp, node: NodeIndex) NodeIndex {
        return if (self.module_offsets.len == 0) node else self.module_offsets[self.active_module] + node;
    }

    fn functionRef(self: *const FlowInterp, handle: NodeIndex) ?FunctionRef {
        if (self.modules.len == 0) return .{ .module = 0, .node = handle };
        for (self.modules, self.module_offsets) |source, offset| {
            if (handle >= offset and handle - offset < source.ir_view.nodeCount()) return .{ .module = source.id, .node = handle - offset };
        }
        return null;
    }

    fn sourceView(self: *const FlowInterp, id: ModuleId) IrView {
        return if (self.modules.len == 0) self.ir_view else self.modules[id].ir_view;
    }

    fn heapAtom(self: *FlowInterp, local: u16) Error!u16 {
        if (self.modules.len == 0 or self.active_module == 0) return local;
        const name = self.nameOfAtom(local) orelse {
            try self.record(0, .identifier, .module_graph_gap);
            return 0;
        };
        return @intCast(@backingInt(try self.modules[0].atoms.intern(name)));
    }

    fn heapName(self: *const FlowInterp, canonical: u16) ?[]const u8 {
        if (self.modules.len == 0) return self.nameOfAtom(canonical);
        return self.modules[0].atoms.getName(@fromBackingInt(@intCast(canonical)));
    }

    fn localHeapAtom(self: *FlowInterp, canonical: u16) Error!u16 {
        if (self.modules.len == 0 or self.active_module == 0) return canonical;
        return self.atomOf(self.heapName(canonical) orelse "", 0);
    }

    fn knownHeapAtom(self: *const FlowInterp, local: u16) ?u16 {
        if (self.modules.len == 0 or self.active_module == 0) return local;
        const name = self.nameOfAtom(local) orelse return null;
        if (object.lookupPredefinedAtom(name)) |atom| return @intCast(@backingInt(atom));
        const atom = self.modules[0].atoms.strings.get(name) orelse return null;
        return @intCast(@backingInt(atom));
    }

    const EvidenceLookup = struct {
        interp: *FlowInterp,
        state: *const State,

        fn requestField(raw: *anyopaque, node: NodeIndex) ?flow_evidence.RequestField {
            const lookup: *EvidenceLookup = @ptrCast(@alignCast(raw));
            return (lookup.interp.evidenceValue(lookup.state, node, 0) orelse return null).request_field;
        }

        fn ioOrigin(raw: *anyopaque, node: NodeIndex) ?flow_evidence.Origin {
            const lookup: *EvidenceLookup = @ptrCast(@alignCast(raw));
            const value = lookup.interp.evidenceValue(lookup.state, node, 0) orelse return null;
            if (value.origins_top) return null;
            if (value.origins.len > 0) {
                const view = value.io_view orelse return null;
                if (!schemaValid(lookup.state, view.*)) return null;
            }
            return (value.io_origin orelse return null).*;
        }
    };

    /// Read provenance already present in the state. Predicate extraction
    /// must never evaluate an expression again or invent another I/O call.
    fn evidenceValue(self: *FlowInterp, st: *const State, node: NodeIndex, depth: u16) ?Value {
        if (depth >= 64) return null;
        switch (self.ir_view.getTag(node) orelse return null) {
            .identifier => {
                const binding = self.ir_view.getBinding(node) orelse return null;
                return switch (binding.kind) {
                    .local, .argument => self.loadLocal(st, packBindingKey(binding.scope_id, binding.slot)),
                    .upvalue => self.captureValue(st, self.upvalueKey(binding) orelse return null),
                    .global, .undeclared_global => (st.heap.get(globalSite(self.knownHeapAtom(binding.name_atom) orelse return null)) orelse return null).summary,
                };
            },
            .member_access => {
                const member = self.ir_view.getMember(node) orelse return null;
                const receiver = self.evidenceValue(st, member.object, depth + 1) orelse return null;
                if (exactRequestField(st, receiver, member.property)) |field| return .{ .request_field = field };
                if (receiver.origins_top) return null;
                const name = self.knownHeapAtom(member.property) orelse return null;
                var found: ?Value = null;
                for (receiver.origins) |site| {
                    const cells = st.heap.get(site) orelse return null;
                    if (!cells.named.contains(name)) return null;
                    for ([_]?Value{ cells.named.get(name), cells.summary }) |possible| if (possible) |value| {
                        if (found) |prior| {
                            if (!valueEql(prior, value)) return null;
                        } else found = value;
                    };
                }
                for ([_]?Value{ st.top_cell.named.get(name), st.top_cell.summary }) |possible| if (possible) |value| {
                    if (found) |prior| {
                        if (!valueEql(prior, value)) return null;
                    } else found = value;
                };
                return found;
            },
            // exhaustive: unsupported evidence expressions provide no exact
            // provenance; their branch capsule is declined, never a proof.
            else => return null,
        }
    }

    fn branchEvidence(self: *FlowInterp, st: *State, condition_node: NodeIndex, negated: bool) Error!void {
        if (!st.path.complete) return;
        var lookup: EvidenceLookup = .{ .interp = self, .state = st };
        const predicate = try flow_evidence.condition(self.mem(), .{ .ir_view = self.ir_view, .userdata = &lookup, .requestField = EvidenceLookup.requestField, .ioOrigin = EvidenceLookup.ioOrigin }, condition_node, negated);
        if (!predicate.complete) {
            st.path.complete = false;
            return;
        }
        st.path = try st.path.withBranch(self.mem(), predicate.constraints);
    }

    fn noteVisited(self: *FlowInterp, tag: NodeTag) void {
        self.visits[@backingInt(tag)] +|= 1;
    }

    /// Analyze one function body with its parameters bound to `params`
    /// (missing entries are `clean`). The result lives in the arena. `func`
    /// is a function expression, an arrow function, or a function declaration.
    ///
    /// The step budget, the activation stack, and the loop stack belong to one
    /// root, so each call starts them afresh. A root that reaches `max_steps`
    /// returns a cleared result with no completion kept as normal.
    pub fn analyzeFunction(self: *FlowInterp, func: NodeIndex, params: []const Value) std.mem.Allocator.Error!FunctionResult {
        return self.analyzeWithEntry(func, params, .{});
    }

    /// Analyze a handler with its first parameter bound to the request's
    /// field-sensitive contents. The origins carry request identity through
    /// the ordinary heap, joins and call summaries; no parallel carrier map
    /// is needed. The report entry point applies the sink policy to this result.
    pub fn analyzeHandler(self: *FlowInterp, func: NodeIndex) std.mem.Allocator.Error!FunctionResult {
        self.persistent_globals = true;
        defer self.persistent_globals = false;
        if (self.analyzePersistentHandler(func)) |result| return result else |err| return switch (err) {
            error.BudgetExhausted => self.budgetResult(),
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn analyzePersistentHandler(self: *FlowInterp, func: NodeIndex) Error!FunctionResult {
        self.root_entry_node = func;
        self.completions = .empty;
        self.unresolved_list = .empty;
        self.persistent_writes = .empty;
        self.verifier_calls = .empty;
        self.pass_entry = null;
        self.phase = .initialization;
        self.sink_events = .empty;
        self.loop_frames = .empty;
        self.activations = .empty;
        self.steps = 0;
        self.recursion_passes_peak = 0;
        self.observed_sources = .empty;
        var persistent: State = .{};
        var root: ?NodeIndex = null;
        for (0..self.ir_view.nodeCount()) |i| {
            const node: NodeIndex = @intCast(i);
            if (self.ir_view.getTag(node) == .program) root = node;
        }
        if (!try self.prepareModules(func)) return self.finish(State.bottom);
        if (self.modules.len > 0) {
            for (self.initialization_order) |id| {
                const saved = self.enterModule(id);
                defer self.leaveModule(saved);
                try self.initializeModule(self.modules[id].root, &persistent);
                if (!persistent.reachable) break;
            }
        } else if (root) |program| try self.initializeModule(program, &persistent);
        // Initializers can halt too. Their effects and sinks remain visible;
        // no handler invocation runs after an unconditional halt.
        if (!persistent.reachable) return self.finish(State.bottom);
        const initial_path = persistent.path;
        persistent = try self.projectPersistent(persistent);
        const function = self.ir_view.getFunction(func) orelse self.ir_view.getFunctionOfDecl(func) orelse {
            _ = try self.missing(func);
            return self.finish(State.bottom);
        };
        var all_completions: std.ArrayList(Completion) = .empty;
        var all_exit = State.bottom;
        var all_returned: ?Value = null;
        // Only the passes below record writes, and every object they allocate
        // is a request object. The entry state of a pass is `persistent` as it
        // stands when the pass starts; the loop replaces it after the pass.
        defer {
            self.pass_entry = null;
            self.phase = .initialization;
        }
        self.phase = .request;
        var pass: u32 = 0;
        while (true) : (pass += 1) {
            var entry = persistent;
            self.pass_entry = &persistent;
            entry.path = if (pass == 0) initial_path else .{ .complete = false };
            // HandlerInstance refreshes a named handler from the shared
            // global cell. A replaced or ambiguous entry is not this body.
            for (0..self.ir_view.nodeCount()) |i| {
                const declaration_node: NodeIndex = @intCast(i);
                const declaration_tag = self.ir_view.getTag(declaration_node) orelse continue;
                if (declaration_tag != .var_decl and declaration_tag != .function_decl) continue;
                const declaration = self.ir_view.getVarDecl(declaration_node) orelse continue;
                if ((declaration_node != func and declaration.init != func) or declaration.binding.kind != .global) continue;
                const selected = (try self.loadGlobal(&entry, declaration.binding.name_atom)) orelse Value.top;
                if (selected.callables_top or selected.callables.len != 1 or selected.callables[0] != self.functionHandle(declaration.init)) try self.record(func, .function_expr, .module_state_unmodeled);
            }
            const request = try self.seedRequest(func, &entry);
            self.completions = .empty;
            try self.bindParams(function, &.{request}, &entry);
            try self.exec(function.body, &entry);
            var exit = entry;
            for (self.completions.items) |completion| exit = try joinStates(self.mem(), exit, completion.state);
            for (self.completions.items) |completion| all_returned = try joinOpt(self.mem(), all_returned, completion.value);
            if (entry.reachable) all_returned = try joinOpt(self.mem(), all_returned, Value.clean);
            try all_completions.appendSlice(self.mem(), self.completions.items);
            all_exit = try joinStates(self.mem(), all_exit, exit);
            const next = try joinStates(self.mem(), persistent, try self.projectPersistent(exit));
            if (stateEql(next, persistent)) break;
            persistent = next;
            if (pass + 1 >= @max(self.max_persistence_passes, 1)) {
                try self.record(func, .function_expr, .fixpoint_limit);
                break;
            }
        }
        self.completions = .empty;
        const unresolved = try self.unresolved_list.toOwnedSlice(self.mem());
        return .{ .returned = all_returned, .exit = all_exit, .completions = try all_completions.toOwnedSlice(self.mem()), .cleared = unresolved.len != 0, .unresolved = unresolved, .persistent_writes = self.persistent_writes.items };
    }

    fn initializeModule(self: *FlowInterp, root: NodeIndex, st: *State) Error!void {
        const saved_completions = self.completions;
        self.completions = .empty;
        defer self.completions = saved_completions;
        const block = self.ir_view.getBlock(root) orelse {
            _ = try self.missing(root);
            return;
        };
        var i: u16 = 0;
        while (i < block.stmts_count and st.reachable) : (i += 1) {
            const node = self.ir_view.getListIndex(block.stmts_start, i);
            switch (self.ir_view.getTag(node) orelse unknown_tag) {
                .export_decl => {
                    const declaration = self.ir_view.getExportDecl(node) orelse {
                        _ = try self.missing(node);
                        continue;
                    };
                    if (declaration.declaration != null_node) try self.exec(declaration.declaration, st);
                    if (declaration.from_module_idx != 0) try self.record(node, .export_decl, .module_graph_gap);
                },
                .import_decl => {
                    const declaration = self.ir_view.getImportDecl(node) orelse continue;
                    const name = self.ir_view.getString(declaration.module_idx) orelse "";
                    if (std.mem.startsWith(u8, name, "zttp:")) {
                        var k: u8 = 0;
                        while (k < declaration.specifiers_count) : (k += 1) {
                            const spec = self.ir_view.getImportSpec(self.ir_view.getListIndex(declaration.specifiers_start, k)) orelse continue;
                            if (self.importedIntrinsic(name, spec.imported_atom)) continue;
                            const resolved = self.importedExport(name, spec.imported_atom) orelse {
                                try self.record(node, .import_decl, .module_graph_gap);
                                continue;
                            };
                            try self.storeGlobal(st, spec.local_binding.name_atom, try self.exportValue(resolved));
                        }
                    } else {
                        if (self.modules.len == 0) {
                            try self.record(node, .import_decl, .module_graph_gap);
                            continue;
                        }
                        var k: u8 = 0;
                        while (k < declaration.specifiers_count) : (k += 1) {
                            const spec = self.ir_view.getImportSpec(self.ir_view.getListIndex(declaration.specifiers_start, k)) orelse continue;
                            const key = packBindingKey(spec.local_binding.scope_id, spec.local_binding.slot);
                            var copied: ?Value = null;
                            for (self.modules[self.active_module].imports) |target| {
                                if (target.binding_key != key or target.target.module >= self.modules.len) continue;
                                const source = self.modules[target.target.module];
                                for (0..source.ir_view.nodeCount()) |n| {
                                    const declaration_node: NodeIndex = @intCast(n);
                                    const tag = source.ir_view.getTag(declaration_node) orelse continue;
                                    if (tag != .var_decl and tag != .function_decl) continue;
                                    const variable = source.ir_view.getVarDecl(declaration_node) orelse continue;
                                    if (variable.init != target.target.node) continue;
                                    const saved = self.enterModule(source.id);
                                    copied = try self.loadGlobal(st, variable.binding.name_atom);
                                    self.leaveModule(saved);
                                }
                            }
                            if (copied == null) try self.record(node, .import_decl, .module_graph_gap);
                            try self.storeGlobal(st, spec.local_binding.name_atom, copied orelse Value.top);
                        }
                    }
                },
                else => try self.exec(node, st),
            }
        }
        // Module `.ret` discards its value but preserves its heap. A failed
        // initializer assertion can therefore update globals subsequently
        // read by the selected handler and by later modules.
        if (self.completions.items.len > 0) {
            var joined = st.*;
            for (self.completions.items) |completion| joined = try joinStates(self.mem(), joined, completion.state);
            st.* = joined;
        }
    }

    fn globalSite(atom: u16) SiteKey {
        return .{ .kind = .module_binding, .node = atom, .context = 0 };
    }

    fn loadGlobal(self: *FlowInterp, st: *const State, atom: u16) Error!?Value {
        return (st.heap.get(globalSite(try self.heapAtom(atom))) orelse return null).summary;
    }

    fn storeGlobal(self: *FlowInterp, st: *State, atom: u16, value: Value) Error!void {
        try st.heap.put(self.mem(), globalSite(try self.heapAtom(atom)), .{ .summary = value });
    }

    /// Retain runtime roots and their object/capture edges, not request-local
    /// bindings or allocations. Callable capture edges matter even for a
    /// closure whose value has no object origin reaching the captured value.
    fn projectPersistent(self: *FlowInterp, st: State) Error!State {
        if (!st.reachable) return State.bottom;
        var out: State = .{ .top_cell = st.top_cell, .varying_control = st.varying_control };
        var pending: std.ArrayList(SiteKey) = .empty;
        var it = st.heap.iterator();
        while (it.next()) |held| if (held.key_ptr.kind == .module_binding or held.key_ptr.kind == .builtin) try pending.append(self.mem(), held.key_ptr.*);
        var pos: usize = 0;
        while (pos < pending.items.len) : (pos += 1) {
            const site = pending.items[pos];
            if (out.heap.contains(site)) continue;
            const cells = st.heap.get(site) orelse continue;
            try out.heap.put(self.mem(), site, cells);
            var values = cells.named.iterator();
            while (values.next()) |held| try self.persistentEdges(st, held.value_ptr.*, &pending);
            if (cells.summary) |value| try self.persistentEdges(st, value, &pending);
        }
        // Unknown writes may have targeted a persistent object even when no
        // named root currently refers to the allocation.
        var top_values = st.top_cell.named.iterator();
        while (top_values.next()) |held| try self.persistentEdges(st, held.value_ptr.*, &pending);
        if (st.top_cell.summary) |value| try self.persistentEdges(st, value, &pending);
        while (pos < pending.items.len) : (pos += 1) {
            const site = pending.items[pos];
            if (out.heap.contains(site)) continue;
            const cells = st.heap.get(site) orelse continue;
            try out.heap.put(self.mem(), site, cells);
            var values = cells.named.iterator();
            while (values.next()) |held| try self.persistentEdges(st, held.value_ptr.*, &pending);
            if (cells.summary) |value| try self.persistentEdges(st, value, &pending);
        }
        return out;
    }

    fn persistentEdges(self: *FlowInterp, st: State, value: Value, pending: *std.ArrayList(SiteKey)) Error!void {
        try pending.appendSlice(self.mem(), value.origins);
        var only_native = value.origins.len > 0;
        for (value.origins) |site| only_native = only_native and site.kind == .builtin;
        if (value.origins_top or (value.callables_top and value.native_export == null and !only_native)) {
            var it = st.heap.iterator();
            while (it.next()) |held| try pending.append(self.mem(), held.key_ptr.*);
        }
        for (value.callables) |handle| {
            const ref = self.functionRef(handle) orelse continue;
            const saved = self.enterModule(ref.module);
            defer self.leaveModule(saved);
            const table = self.captures orelse continue;
            const function = self.ir_view.getFunction(ref.node) orelse continue;
            for (table.upvalues(function.scope_id)) |key| try pending.append(self.mem(), self.captureSite(key));
        }
    }

    pub fn analyzeHandlerReport(self: *FlowInterp, func: NodeIndex) Error!HandlerReport {
        const result = try self.analyzeHandler(func);
        return self.finishHandlerReport(result);
    }

    fn seedRequest(self: *FlowInterp, func: NodeIndex, entry: *State) Error!Value {
        const arena = self.mem();
        const request_site: SiteKey = .{ .kind = .request, .node = func, .context = self.active_module };
        const headers_site: SiteKey = .{ .kind = .headers, .node = func, .context = self.active_module };
        const query_site: SiteKey = .{ .kind = .query, .node = func, .context = self.active_module };
        const headers: Value = .{ .origins = try arena.dupe(SiteKey, &.{headers_site}) };
        const query: Value = .{ .origins = try arena.dupe(SiteKey, &.{query_site}) };
        const request: Value = .{ .origins = try arena.dupe(SiteKey, &.{request_site}) };
        const input = Value.labelled(.{ .user_input = true });
        var request_cells: Cells = .{ .summary = input };
        var headers_cells: Cells = .{ .summary = input };
        try request_cells.named.put(arena, @backingInt(object.Atom.headers), headers);
        try request_cells.named.put(arena, @backingInt(object.Atom.query), query);
        var authorization = Value.labelled(.{ .user_input = true, .credential = true });
        authorization.source_exact = true;
        try headers_cells.named.put(arena, @backingInt(object.Atom.authorization), authorization);
        try entry.heap.put(arena, request_site, try joinCells(arena, entry.heap.get(request_site) orelse .{}, request_cells));
        try entry.heap.put(arena, headers_site, try joinCells(arena, entry.heap.get(headers_site) orelse .{}, headers_cells));
        try entry.heap.put(arena, query_site, try joinCells(arena, entry.heap.get(query_site) orelse .{}, .{ .summary = input }));
        return request;
    }

    fn analyzeWithEntry(self: *FlowInterp, func: NodeIndex, params: []const Value, entry: State) std.mem.Allocator.Error!FunctionResult {
        if (self.analyzeRoot(func, params, entry)) |result| {
            return result;
        } else |err| switch (err) {
            error.BudgetExhausted => return self.budgetResult(),
            error.OutOfMemory => return error.OutOfMemory,
        }
    }

    /// The result of a root that reached `max_steps`: cleared, with the
    /// unresolved entries recorded so far, and no value or state to trust.
    fn budgetResult(self: *FlowInterp) std.mem.Allocator.Error!FunctionResult {
        const unresolved = try self.unresolved_list.toOwnedSlice(self.mem());
        self.completions = .empty;
        self.loop_frames = .empty;
        self.activations = .empty;
        return .{
            .returned = Value.top,
            .exit = .{},
            .completions = &.{},
            .cleared = true,
            .unresolved = unresolved,
            .persistent_writes = self.persistent_writes.items,
        };
    }

    fn analyzeRoot(self: *FlowInterp, func: NodeIndex, params: []const Value, entry: State) Error!FunctionResult {
        self.completions = .empty;
        self.unresolved_list = .empty;
        self.persistent_writes = .empty;
        self.verifier_calls = .empty;
        self.pass_entry = null;
        self.sink_events = .empty;
        self.loop_frames = .empty;
        self.activations = .empty;
        self.steps = 0;
        self.recursion_passes_peak = 0;
        self.observed_sources = .empty;
        var st = entry;

        // The accessors read payload words, so the tag is checked first: a
        // node of any other tag would be decoded as a function.
        const func_tag = self.ir_view.getTag(func) orelse unknown_tag;
        const function = (if (func_tag == .function_expr or func_tag == .arrow_function)
            self.ir_view.getFunction(func)
        else if (func_tag == .function_decl)
            self.ir_view.getFunctionOfDecl(func)
        else
            null) orelse {
            _ = try self.missing(func);
            return self.finish(State.bottom);
        };

        try self.bindParams(function, params, &st);
        try self.exec(function.body, &st);
        return self.finish(st);
    }

    /// Bind parameter `i` to `params[i]`, canonicalized, joined with the
    /// default value when the IR has one. A missing argument is `clean`.
    fn bindParams(self: *FlowInterp, function: ir.Node.FunctionExpr, params: []const Value, st: *State) Error!void {
        var i: usize = 0;
        while (i < function.params_count) : (i += 1) {
            const param_idx = self.ir_view.getListIndex(function.params_start, @intCast(i));
            const param_tag = self.ir_view.getTag(param_idx) orelse unknown_tag;
            const binding = self.ir_view.paramBinding(param_idx) orelse {
                try self.record(param_idx, param_tag, .refused_by_parser);
                continue;
            };
            self.noteVisited(param_tag);
            // The slices of a parameter belong to the caller and may be
            // unsorted, so the analysis keeps its own canonical copy.
            var value = if (i < params.len) try canonicalValue(self.mem(), params[i]) else Value.clean;
            // A default value joins the passed one: the caller may omit it.
            if (param_tag == .pattern_element) {
                if (self.ir_view.getPatternElem(param_idx)) |elem| {
                    if (elem.default_value != null_node) {
                        // The abstract join does not prove that the optional
                        // fallback executes on a concrete invocation.
                        st.path = .{ .complete = false };
                        // The profile refuses default parameters (ZTS054), so no handler reaches this
                        // line today. It keeps the rule if the parser admits them: the default is
                        // chosen when the passed value is absent.
                        self.markControl(st, param_idx, value);
                        const fallback = try self.eval(elem.default_value, st);
                        value = try joinValue(self.mem(), value, fallback);
                    }
                }
            }
            try self.storeLocal(st, packBindingKey(binding.scope_id, binding.slot), value);
        }
    }

    fn finish(self: *FlowInterp, fallthrough: State) Error!FunctionResult {
        const arena = self.mem();
        var returned: ?Value = null;
        var exit = State.bottom;
        // One loop per fold: `mergeSorted` grows the last allocation in place.
        for (self.completions.items) |completion| returned = try joinOpt(arena, returned, completion.value);
        for (self.completions.items) |completion| exit = try joinStates(arena, exit, completion.state);
        if (fallthrough.reachable) {
            returned = try joinOpt(arena, returned, Value.clean);
            exit = try joinStates(arena, exit, fallthrough);
        }
        const completions = try self.completions.toOwnedSlice(arena);
        const unresolved = try self.unresolved_list.toOwnedSlice(arena);
        return .{
            .returned = returned,
            .exit = exit,
            .completions = completions,
            .cleared = unresolved.len > 0,
            .unresolved = unresolved,
            .persistent_writes = self.persistent_writes.items,
        };
    }

    /// Whether a flow differs between requests: a clock or random read, or a value the
    /// analysis cannot follow. Request data does not count.
    fn varyingFlow(flow: Flow) bool {
        return flow.labels.nondeterministic or flow.labels.unknown;
    }

    /// Record the control decision `node` of the active module on `st`. The first decision
    /// on a path keeps the mark, so the site is the first branch that the response follows.
    fn markSite(self: *const FlowInterp, st: *State, node: NodeIndex) void {
        if (st.varying_control == null) st.varying_control = .{ .module = self.active_module, .node = node };
    }

    /// A control decision `node` on `v`: when `v` varies, mark `st`, and so every successor
    /// state. This is a mark on the state and not a data label, so `no_secret_leakage` does
    /// not see it (D9).
    fn markControl(self: *const FlowInterp, st: *State, node: NodeIndex, v: Value) void {
        if (varyingFlow(v.flow())) self.markSite(st, node);
    }

    /// `markControl` for an operand that may be absent, such as the results of a callback loop.
    fn markControlOpt(self: *const FlowInterp, st: *State, node: NodeIndex, v: ?Value) void {
        if (v) |value| self.markControl(st, node, value);
    }

    fn observeSink(self: *FlowInterp, node: NodeIndex, st: *const State, sink: InputSink, reached: Flow) Error!void {
        const callsite = if (self.activations.items.len > 0) self.root_callsite else null;
        for (self.sink_events.items) |*event| {
            if (event.source_node == node and event.module == self.active_module and event.callsite == callsite and event.sink == sink and samePath(event.path, st.path)) {
                event.reached = combineFlows(event.reached, reached);
                event.varying_control = smallerSite(event.varying_control, st.varying_control);
                return;
            }
        }
        try self.sink_events.append(self.mem(), .{ .node = if (self.active_module == 0) node else self.root_callsite orelse self.root_entry_node, .source_node = node, .module = self.active_module, .callsite = callsite, .sink = sink, .reached = reached, .path = st.path, .varying_control = st.varying_control });
    }

    fn observeEgress(self: *FlowInterp, node: NodeIndex, st: *const State, args: []const Value) Error!void {
        try self.observeSink(node, st, .egress_url, try self.deepFlow(st, &.{argAt(args, 0)}));
        if (args.len < 2) return;
        const options = args[1];
        if (options.origins_top) {
            try self.observeSink(node, st, .egress_opaque, try self.deepFlow(st, &.{options}));
            return;
        }
        inline for (.{
            .{ object.Atom.query, InputSink.egress_url },
            .{ object.Atom.body, InputSink.egress_body },
            .{ object.Atom.headers, InputSink.egress_headers },
        }) |field| {
            const held = try self.storedRead(st, options, .{ .name = @backingInt(field[0]) });
            try self.observeSink(node, st, field[1], try self.deepFlow(st, &.{held}));
        }
    }

    fn makeResponse(self: *FlowInterp, st: *State, node: NodeIndex, row: OperationRow, args: []const Value) Error!Value {
        const site: SiteKey = .{ .kind = .response, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
        const header_site: SiteKey = .{ .kind = .response_headers, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
        const response = try self.siteValue(site, null);
        const headers = try self.siteValue(header_site, null);
        var cells = st.heap.get(site) orelse Cells{};
        cells.html_possible = cells.html_possible or std.mem.eql(u8, row.name, "html");
        try st.heap.put(self.mem(), site, cells);

        var body_flow = try self.deepFlow(st, &.{argAt(args, 0)});
        if (std.mem.eql(u8, row.name, "json")) body_flow = DefenseEdge.drop_html.apply(body_flow);
        const redirect = std.mem.eql(u8, row.name, "redirect");
        const body = if (redirect) Value.clean else Value.flowing(body_flow);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.body), body);
        const status = if (redirect)
            argAt(args, 1)
        else if (args.len < 2)
            Value.clean
        else
            try self.storedRead(st, argAt(args, 1), .{ .name = @backingInt(object.Atom.status) });
        const status_value = Value.flowing(try self.deepFlow(st, &.{status}));
        try self.weakWriteSite(st, site, @backingInt(object.Atom.status), status_value);
        try self.weakWriteSite(st, site, try self.atomOf("statusText", 0), status_value);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.ok), status_value);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.headers), headers);
        if (redirect) {
            try self.weakWriteSite(st, header_site, try self.atomOf("Location", 0), Value.flowing(body_flow));
        } else {
            try self.weakWriteSite(st, header_site, @backingInt(object.Atom.@"content-type"), .{ .html_type = std.mem.eql(u8, row.name, "html") });
        }
        // The helpers copy each own string member of init.headers into the
        // response headers (`http.zig` `withInitHeaders`). The write takes the
        // deep flow of the whole init.headers value into the unnamed cell, so a
        // member that width subtyping hides from the declared type keeps its
        // labels. Copied response-header fields remain mutable afterwards.
        if (!redirect and args.len > 1) {
            const init_headers = try self.storedRead(st, argAt(args, 1), .{ .name = @backingInt(object.Atom.headers) });
            try self.weakWriteSite(st, header_site, null, Value.flowing(try self.deepFlow(st, &.{init_headers})));
        }
        return response;
    }

    /// Fetch reads a fresh upstream response. Its arguments have already
    /// crossed their egress sinks; the result's source is the declared host
    /// read, not the caller's request object or its credential-bearing cells.
    fn makeFetchResponse(self: *FlowInterp, st: *State, node: NodeIndex, resolved: ModuleExport) Error!Value {
        const site: SiteKey = .{ .kind = .response, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
        const header_site: SiteKey = .{ .kind = .response_headers, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
        const response = try self.siteValue(site, null);
        const headers = try self.siteValue(header_site, null);
        // A response from the network differs between runs of the same
        // request. The fetch path returns before the generic export path sets
        // this label, so it is set here.
        var source_labels = resolved.func.return_labels.without(.{ .validated = true });
        if (readsVaryingSource(resolved)) source_labels.nondeterministic = true;
        const source = Value.labelled(source_labels);
        var cells = st.heap.get(site) orelse Cells{};
        cells.html_possible = true;
        try st.heap.put(self.mem(), site, cells);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.body), source);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.status), source);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.ok), source);
        try self.weakWriteSite(st, site, try self.atomOf("statusText", 0), source);
        try self.weakWriteSite(st, site, @backingInt(object.Atom.headers), headers);
        try self.weakWriteSite(st, header_site, null, source);
        return response;
    }

    fn observeResponse(self: *FlowInterp, node: NodeIndex, st: *const State, returned: Value) Error!void {
        var container = false;
        var unknown_shape = returned.origins_top;
        var html = false;
        var structural = false;
        for (returned.origins) |site| {
            switch (site.kind) {
                .response => {
                    container = true;
                    if (st.heap.get(site)) |cells| html = html or cells.html_possible;
                },
                .literal, .function, .request, .headers, .query, .response_headers, .router_result, .router_params, .allocated_array => {
                    container = true;
                    structural = true;
                },
                .allocated_any, .native, .builtin, .capture, .module_binding => unknown_shape = true,
            }
        }
        if (unknown_shape or !container) {
            const reached = try self.deepFlow(st, &.{returned});
            try self.observeSink(node, st, .response_other, reached);
            if (unknown_shape) try self.observeSink(node, st, .response_html, reached);
            return;
        }
        const body = try self.storedRead(st, returned, .{ .name = @backingInt(object.Atom.body) });
        const status = try self.storedRead(st, returned, .{ .name = @backingInt(object.Atom.status) });
        const headers = try self.storedRead(st, returned, .{ .name = @backingInt(object.Atom.headers) });
        try self.observeSink(node, st, .response_other, try self.deepFlow(st, &.{ body, status, headers }));
        // A structural response's header values can choose HTML. Without a
        // known format we check its current body against the HTML requirement.
        if (structural and (try self.visible(st, returned, @backingInt(object.Atom.headers))) != null) {
            const content_type = try self.readHeader(st, headers, .{ .name = @backingInt(object.Atom.@"content-type") });
            html = html or content_type.html_type != false;
        }
        if (st.top_cell.summary != null or st.top_cell.named.contains(@backingInt(object.Atom.headers)) or
            st.top_cell.named.contains(@backingInt(object.Atom.@"content-type"))) html = true;
        if (html) try self.observeSink(node, st, .response_html, try self.deepFlow(st, &.{body}));
    }

    /// The position of a site, with the file of a dependency. Null when the node has no
    /// location. The file borrows the module view.
    fn branchCause(self: *const FlowInterp, site: ?ControlSite) ?report_types.BranchCause {
        const found = site orelse return null;
        const loc = self.sourceView(found.module).getLoc(found.node) orelse return null;
        return .{ .line = loc.line, .column = loc.column, .file = self.dependencyFile(found.module) };
    }

    /// The path of a dependency, borrowed from the module view. Null for the checked file: a
    /// line with no file is a line of that file.
    fn dependencyFile(self: *const FlowInterp, module: ModuleId) ?[]const u8 {
        return if (module == 0 or self.modules.len == 0) null else self.modules[module].path;
    }

    fn finishHandlerReport(self: *FlowInterp, result: FunctionResult) Error!HandlerReport {
        for (result.completions) |completion| {
            if (completion.value) |v| {
                try self.observeResponse(completion.node, &completion.state, v);
            }
        }
        var properties: report_types.FlowProperties = .{};
        var diagnostics: std.ArrayList(report_types.Diagnostic) = .empty;
        // A labelled value that reaches the response clears `deterministic` as a value cause.
        // The smallest branch site among the response events is the branch cause.
        var value_varies = false;
        var branch: ?ControlSite = null;
        // The smallest sink site that holds data of unknown origin explains `no_secret_leakage`.
        // A secret has its own diagnostic, and the HTML event repeats the response event.
        var unknown_sink: ?ControlSite = null;
        for (self.sink_events.items) |event| {
            const labels = event.reached.labels;
            if (labels.secret or labels.unknown) properties.no_secret_leakage = false;
            if (labels.credential or labels.unknown) properties.no_credential_leakage = false;
            if (event.sink != .response_html and labels.unknown and !labels.secret) {
                unknown_sink = smallerSite(unknown_sink, .{ .module = event.module, .node = event.source_node });
            }
            if (event.sink == .response_other and (labels.nondeterministic or labels.unknown)) {
                properties.deterministic = false;
                value_varies = true;
            }
            if (event.sink == .response_other) if (event.varying_control) |site| {
                properties.deterministic = false;
                branch = smallerSite(branch, site);
            };
            if (!inputAccepted(event.reached, event.sink, .input_validated)) properties.input_validated = false;
            if (!inputAccepted(event.reached, event.sink, .injection_safe)) properties.injection_safe = false;
            if (!inputAccepted(event.reached, event.sink, .pii_contained)) properties.pii_contained = false;

            // The HTML event decides injection only; the ordinary response
            // event already reports secret and credential provenance.
            if (event.sink != .response_html) {
                if (labels.secret) try self.addReportDiagnostic(&diagnostics, try self.reportDiagnostic(event, .secret, result.cleared));
                if (labels.credential) try self.addReportDiagnostic(&diagnostics, try self.reportDiagnostic(event, .credential, result.cleared));
            }
            const unsafe_input = if (event.sink == .response_html)
                !inputAccepted(event.reached, event.sink, .injection_safe)
            else
                !inputAccepted(event.reached, event.sink, .input_validated);
            // Unknown provenance is an unproven property, not a constructed
            // counterexample. In particular, an unknown HTML body must not
            // borrow a different response field's user-input label.
            if (labels.user_input and !labels.unknown and unsafe_input) {
                try self.addReportDiagnostic(&diagnostics, try self.reportDiagnostic(event, .input, result.cleared));
            }
        }
        if (result.cleared) properties = .{
            .no_secret_leakage = false,
            .no_credential_leakage = false,
            .input_validated = false,
            .pii_contained = false,
            .injection_safe = false,
            .deterministic = false,
        };
        var defended: std.ArrayList(report_types.DefendedPath) = .empty;
        if (!result.cleared) {
            inline for (@typeInfo(InputProperty).@"enum".field_names) |field| {
                const property: InputProperty = @fromBackingInt(@intCast(@backingInt(@field(InputProperty, field))));
                if (@field(properties, field)) {
                    var exposed = false;
                    for (self.sink_events.items) |event| {
                        if (!event.reached.exposed()) continue;
                        switch (requirement(event.sink, property)) {
                            .not_governed => continue,
                            .no_defense => {
                                exposed = true;
                            },
                            .defense => |defense| {
                                exposed = true;
                                const guard = switch (defense) {
                                    .schema_checked => event.reached.schema_guard,
                                    .html_escaped => event.reached.html_guard,
                                } orelse continue;
                                const guard_loc = self.sourceView(guard.module).getLoc(guard.node);
                                const sink_loc = self.sourceView(event.module).getLoc(event.source_node);
                                try defended.append(self.mem(), .{
                                    .property = @field(counterexample.PropertyTag, field),
                                    .safe_form = .validated,
                                    .guard_func = guard.func,
                                    .guard_line = if (guard_loc) |loc| loc.line else 0,
                                    .guard_file = self.dependencyFile(guard.module),
                                    .sink_label = sinkLabel(event.sink),
                                    .sink_line = if (sink_loc) |loc| loc.line else 0,
                                    .sink_file = self.dependencyFile(event.module),
                                });
                            },
                        }
                    }
                    if (!exposed and self.observed_sources.user_input) try defended.append(self.mem(), .{ .property = @field(counterexample.PropertyTag, field), .safe_form = .never_reached });
                }
            }
            if (properties.no_secret_leakage and self.observed_sources.secret) try defended.append(self.mem(), .{ .property = .no_secret_leakage, .safe_form = .never_reached });
            if (properties.no_credential_leakage and self.observed_sources.credential) try defended.append(self.mem(), .{ .property = .no_credential_leakage, .safe_form = .never_reached });
        }
        // A cleared evaluation proves no property, whatever the sinks hold.
        if (result.cleared) unknown_sink = if (result.unresolved.len == 0)
            null
        else
            .{ .module = result.unresolved[0].module, .node = result.unresolved[0].node };
        return .{
            .evaluation = result,
            .properties = properties,
            .diagnostics = try diagnostics.toOwnedSlice(self.mem()),
            .events = try self.sink_events.toOwnedSlice(self.mem()),
            .defended_paths = try defended.toOwnedSlice(self.mem()),
            .deterministic_branch = if (result.cleared or value_varies) null else self.branchCause(branch),
            .unknown_origin = self.branchCause(unknown_sink),
        };
    }

    fn sinkLabel(sink: InputSink) []const u8 {
        return switch (sink) {
            .response_html => "Response.html",
            .response_other, .response_init => "Response",
            .log => "console.log",
            .egress_url => "fetchSync URL",
            .egress_body => "fetchSync body",
            .egress_headers => "fetchSync headers",
            .egress_opaque => "fetchSync options",
        };
    }

    fn addReportDiagnostic(self: *FlowInterp, diagnostics: *std.ArrayList(report_types.Diagnostic), value: report_types.Diagnostic) Error!void {
        for (diagnostics.items) |*prior| {
            if (prior.node == value.node and prior.kind == value.kind and std.mem.eql(u8, prior.message, value.message)) {
                if (prior.witness == null and value.witness != null) {
                    prior.witness = value.witness;
                    prior.help = value.help;
                }
                return;
            }
        }
        try diagnostics.append(self.mem(), value);
    }

    fn reportDiagnostic(self: *FlowInterp, event: SinkEvent, label: DiagnosticLabel, cleared: bool) Error!report_types.Diagnostic {
        var diagnostic = sinkDiagnostic(event, label);
        const source_view = self.sourceView(event.module);
        const loc = source_view.getLoc(event.source_node);
        if (event.module != 0 and event.module < self.modules.len) {
            diagnostic.help = try self.mem().print("{s} (in {s}:{d}:{d})", .{ diagnostic.help orelse "", self.modules[event.module].path, if (loc) |at| at.line else 0, if (loc) |at| at.column else 0 });
        }
        if (event.callsite) |callsite| if (self.sourceView(0).getLoc(callsite)) |at| {
            diagnostic.help = try self.mem().print("{s} (reached through the call at line {d}, column {d})", .{ diagnostic.help orelse "", at.line, at.column });
        };
        if (!cleared and event.path.complete and event.reached.witness_complete and !event.reached.labels.unknown) {
            const property = report_types.propertyTagForKind(diagnostic.kind) orelse return diagnostic;
            const position: counterexample.SourceSpan = .{ .line = if (loc) |at| at.line else 0, .column = if (loc) |at| at.column else 0 };
            const constraints = try event.path.flatConstraints(self.mem());
            var solved = try counterexample.solve(self.mem(), .{ .property = property, .origin = position, .sink = position, .summary = diagnostic.message, .constraints = constraints, .io_calls = event.path.io_calls });
            defer solved.deinit(self.mem());
            if (try flow_evidence.candidateSatisfies(self.mem(), constraints, solved)) diagnostic.witness = .{ .path_constraints = constraints, .io_calls = event.path.io_calls };
        }
        return diagnostic;
    }

    // --- unresolved records ---

    fn record(self: *FlowInterp, node: NodeIndex, tag: NodeTag, owner: Owner) Error!void {
        try self.unresolved_list.append(self.mem(), .{ .node = node, .tag = tag, .owner = owner, .module = self.active_module });
    }

    /// An unresolved expression: the analysis could not follow it, so the
    /// value is `top` and the function result is cleared.
    fn unresolvedNode(self: *FlowInterp, node: NodeIndex, tag: NodeTag) Error!Value {
        try self.record(node, tag, ownerOf(tag));
        return Value.top;
    }

    /// A node the rule needs and the accessor cannot read. The parser does not
    /// produce this, so it is recorded under `unknown_tag` as not produced.
    fn missing(self: *FlowInterp, node: NodeIndex) Error!Value {
        try self.record(node, unknown_tag, .not_produced);
        return Value.top;
    }

    /// Count one `eval` or `exec` visit against the budget. Exhaustion is
    /// recorded here and unwinds to `analyzeFunction`.
    fn tick(self: *FlowInterp, node: NodeIndex, tag: NodeTag) Error!void {
        self.steps +|= 1;
        if (self.steps > self.max_steps) {
            try self.record(node, tag, .budget_limit);
            return error.BudgetExhausted;
        }
    }

    /// Take one level of native stack for an `eval` or `exec` call. The caller
    /// gives it back with `defer self.native_depth -= 1`. The level is not
    /// taken when this fails.
    fn enter(self: *FlowInterp, node: NodeIndex, tag: NodeTag) Error!void {
        if (self.native_depth >= max_native_depth) {
            try self.record(node, tag, .budget_limit);
            return error.BudgetExhausted;
        }
        self.native_depth += 1;
    }

    // --- bindings and capture cells (P4) ---

    fn isCaptured(self: *const FlowInterp, key: u32) bool {
        const table = self.captures orelse return false;
        return table.captured.contains(key);
    }

    fn captureSite(self: *const FlowInterp, key: u32) SiteKey {
        return .{ .kind = .capture, .node = key, .context = self.active_module };
    }

    /// The content of a capture cell. A cell nothing wrote stands for the
    /// runtime's `undefined`, which is `clean`: a closure is created after the
    /// declaration it reads, in the activation that declared it.
    fn captureValue(self: *const FlowInterp, st: *const State, key: u32) Value {
        const cells = st.heap.get(self.captureSite(key)) orelse return Value.clean;
        return cells.summary orelse Value.clean;
    }

    /// Every write to a captured binding is weak. One cell stands for every
    /// activation of the declaring function and every loop iteration, so a
    /// strong write by one of them would hide what another stored.
    fn weakWriteCapture(self: *FlowInterp, st: *State, key: u32, v: Value) Error!void {
        try self.weakWriteSite(st, self.captureSite(key), null, v);
    }

    /// Store `v` in the binding `key` of the running function: a weak write to
    /// its capture cell when a closure captures it, else a strong update of
    /// `env`.
    fn storeLocal(self: *FlowInterp, st: *State, key: u32, v: Value) Error!void {
        if (self.isCaptured(key)) {
            try self.weakWriteCapture(st, key, v);
        } else {
            try st.env.put(self.mem(), key, v);
        }
    }

    /// The value of the binding `key`, or null when it is a function-local
    /// binding that no declaration has run for.
    fn loadLocal(self: *const FlowInterp, st: *const State, key: u32) ?Value {
        if (self.isCaptured(key)) return self.captureValue(st, key);
        return st.env.get(key);
    }

    /// The source key of an upvalue reference, or null when no capture table
    /// places it.
    fn upvalueKey(self: *const FlowInterp, binding: ir.BindingRef) ?u32 {
        const table = self.captures orelse return null;
        return table.source(binding.scope_id, binding.slot);
    }

    // --- module-level functions (P4) ---

    /// The function a module-level name resolves to, or null. A name resolves
    /// when a declaration in the program binds it (the parser refuses a second
    /// one, ZTS019), that declaration is a function declaration or a `const`
    /// arrow function at the top level (so module initialization runs it before
    /// any request), and no assignment targets the name. Anything else stays
    /// module state.
    fn moduleFunction(self: *FlowInterp, atom: u16) Error!?NodeIndex {
        const names = try self.moduleNames();
        return names.functions.get(atom);
    }

    /// Whether the module level declares, imports, or assigns `atom`. Such a
    /// name replaces a builtin global of the same name at runtime.
    fn moduleBinds(self: *FlowInterp, atom: u16) Error!bool {
        const names = try self.moduleNames();
        return names.bound.contains(atom);
    }

    /// The virtual-module export that a module-level name resolves to, or
    /// null. A name resolves when a declaration binds it (the parser refuses a
    /// second one, ZTS019), that declaration is an import specifier from a
    /// `zttp:` path whose module exports the imported name, and no assignment
    /// targets the name. An import from a user module, or of a name with no
    /// export, stays module state.
    fn moduleExport(self: *FlowInterp, atom: u16) Error!?ModuleExport {
        const names = try self.moduleNames();
        return names.exports.get(atom);
    }

    fn moduleNames(self: *FlowInterp) Error!ModuleNames {
        if (self.module_names) |names| return names;
        const built = try self.buildModuleNames();
        self.module_names = built;
        return built;
    }

    /// Record the declaration node of a module name. The parser refuses a second
    /// declaration of one module name (ZTS019), so each atom has one node.
    fn recordDeclaration(
        self: *FlowInterp,
        declared: *std.AutoHashMapUnmanaged(u16, NodeIndex),
        atom: u16,
        decl: NodeIndex,
    ) Error!void {
        try declared.put(self.mem(), atom, decl);
    }

    fn buildModuleNames(self: *FlowInterp) Error!ModuleNames {
        const arena = self.mem();
        const view = self.ir_view;
        var declared: std.AutoHashMapUnmanaged(u16, NodeIndex) = .empty;
        var assigned: std.AutoHashMapUnmanaged(u16, void) = .empty;
        var direct: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        const Imported = struct { module: []const u8, atom: u16 };
        var imported: std.AutoHashMapUnmanaged(u16, Imported) = .empty;

        var i: usize = 0;
        while (i < view.nodeCount()) : (i += 1) {
            const idx: NodeIndex = @intCast(i);
            const tag = view.getTag(idx) orelse continue;
            switch (tag) {
                .var_decl, .function_decl => {
                    const vd = view.getVarDecl(idx) orelse continue;
                    if (vd.binding.kind == .global) try self.recordDeclaration(&declared, vd.binding.name_atom, idx);
                },
                // A named specifier maps its local name to the module path and
                // the exported name. An assignment to the local name decides
                // whether it still resolves to that export.
                .import_decl => {
                    const decl = view.getImportDecl(idx) orelse continue;
                    const module = view.getString(decl.module_idx) orelse continue;
                    var k: u8 = 0;
                    while (k < decl.specifiers_count) : (k += 1) {
                        const spec_idx = view.getListIndex(decl.specifiers_start, k);
                        const spec = view.getImportSpec(spec_idx) orelse continue;
                        if (spec.kind != .named or spec.local_binding.kind != .global) continue;
                        try imported.put(arena, spec.local_binding.name_atom, .{ .module = module, .atom = spec.imported_atom });
                    }
                },
                // An import or a pattern binding that binds a module name
                // is a declaration and is never a function.
                .import_specifier => {
                    const spec = view.getImportSpec(idx) orelse continue;
                    if (spec.local_binding.kind == .global) {
                        try self.recordDeclaration(&declared, spec.local_binding.name_atom, null_node);
                    }
                },
                .pattern_element => {
                    const elem = view.getPatternElem(idx) orelse continue;
                    if (elem.binding.kind == .global) {
                        try self.recordDeclaration(&declared, elem.binding.name_atom, null_node);
                    }
                },
                .assignment => {
                    const asg = view.getAssignment(idx) orelse continue;
                    if ((view.getTag(asg.target) orelse continue) != .identifier) continue;
                    const binding = view.getBinding(asg.target) orelse continue;
                    if (binding.kind == .global or binding.kind == .undeclared_global) {
                        try assigned.put(arena, binding.name_atom, {});
                    }
                },
                .program => {
                    const block = view.getBlock(idx) orelse continue;
                    var k: u16 = 0;
                    while (k < block.stmts_count) : (k += 1) {
                        const stmt = view.getListIndex(block.stmts_start, k);
                        try direct.put(arena, stmt, {});
                        if ((view.getTag(stmt) orelse continue) != .export_decl) continue;
                        const export_decl = view.getExportDecl(stmt) orelse continue;
                        if (export_decl.declaration != null_node) try direct.put(arena, export_decl.declaration, {});
                    }
                },
                // exhaustive: every other tag neither declares a module name
                // nor assigns one, and holds no program body.
                else => {},
            }
        }

        var resolved: std.AutoHashMapUnmanaged(u16, NodeIndex) = .empty;
        var it = declared.iterator();
        while (it.next()) |entry| {
            const atom = entry.key_ptr.*;
            const decl = entry.value_ptr.*;
            if (decl == null_node) continue;
            if (assigned.contains(atom) or !direct.contains(decl)) continue;
            const vd = view.getVarDecl(decl) orelse continue;
            const init_tag = view.getTag(vd.init) orelse continue;
            const is_function = switch ((view.getTag(decl) orelse continue)) {
                .function_decl => init_tag == .function_expr or init_tag == .arrow_function,
                .var_decl => vd.kind == .@"const" and init_tag == .arrow_function,
                // exhaustive: only a function declaration and a `const` arrow
                // are recorded as declarations above, so no other tag arrives.
                else => false,
            };
            if (is_function) try resolved.put(arena, atom, vd.init);
        }

        var exports: std.AutoHashMapUnmanaged(u16, ModuleExport) = .empty;
        var import_it = imported.iterator();
        while (import_it.next()) |entry| {
            const atom = entry.key_ptr.*;
            if (!declared.contains(atom) or assigned.contains(atom)) continue;
            const resolved_export = self.importedExport(entry.value_ptr.module, entry.value_ptr.atom) orelse continue;
            try exports.put(arena, atom, resolved_export);
        }

        var bound: std.AutoHashMapUnmanaged(u16, void) = .empty;
        var declared_it = declared.keyIterator();
        while (declared_it.next()) |atom| try bound.put(arena, atom.*, {});
        var assigned_it = assigned.keyIterator();
        while (assigned_it.next()) |atom| try bound.put(arena, atom.*, {});
        return .{ .functions = resolved, .exports = exports, .bound = bound };
    }

    // --- calls (P4) ---

    /// `args` as the exact list of a callee's parameters: surplus arguments are
    /// dropped (the callee cannot read them) and missing ones are `clean`.
    fn fitArgs(self: *FlowInterp, function: ir.Node.FunctionExpr, args: []const Value) Error![]const Value {
        const fitted = try self.mem().alloc(Value, function.params_count);
        for (fitted, 0..) |*slot, i| slot.* = if (i < args.len) args[i] else Value.clean;
        return fitted;
    }

    /// The state a callee starts from and a summary carries: the heap and the
    /// cells of unnamed writes, and no bindings.
    fn heapState(st: *const State) State {
        return .{ .heap = st.heap, .top_cell = st.top_cell, .path = st.path, .varying_control = st.varying_control };
    }

    fn applyOrdinaryCall(self: *FlowInterp, node: NodeIndex, callee: Value, args: []const Value, st: *State) Error!Value {
        if (callee.callables_top) {
            try self.record(node, .call, .unknown_callee);
            return Value.top;
        }
        // The runtime fails with `NotCallable`.
        if (callee.callables.len == 0) {
            try self.record(node, .call, .no_operation_rule);
            return Value.top;
        }

        // Which callee runs is control flow, so every one of them does and the
        // results join. A result chosen through a labelled callee carries its
        // labels, as a read through a labelled key does.
        const joined = try self.runCallables(callee.callables, args, st);
        return self.takeSummary(node, st, joined, callee.flow());
    }

    /// Run every function of `callables` from `st` and join the summaries.
    fn runCallables(self: *FlowInterp, callables: []const NodeIndex, args: []const Value, st: *const State) Error!Summary {
        var joined = Summary.bottom;
        var entry = st.*;
        if (callables.len != 1) entry.path = .{ .complete = false };
        for (callables) |func_node| {
            joined = try joinSummary(self.mem(), joined, try self.invoke(func_node, args, &entry));
        }
        return joined;
    }

    /// Continue the caller from the joined summary of a call: its heap, and its
    /// value with `flow` added as data. A summary with no reachable completion
    /// leaves the caller unreachable.
    fn takeSummary(self: *FlowInterp, node: NodeIndex, st: *State, joined: Summary, flow: Flow) Error!Value {
        if (!joined.state.reachable) {
            // No completion is reachable. The bindings stay readable for the
            // dead code that follows in the same expression.
            st.reachable = false;
            return Value.clean;
        }
        st.heap = joined.state.heap;
        st.top_cell = joined.state.top_cell;
        st.path = joined.state.path;
        if (st.varying_control == null) st.varying_control = joined.state.varying_control;
        if (varyingFlow(flow)) self.markSite(st, node);
        return withFlow(joined.value orelse Value.clean, flow);
    }

    // --- builtin globals and operations (P5a) ---

    fn nameOfAtom(self: *const FlowInterp, atom: u16) ?[]const u8 {
        return atom_table.AtomTable.nameOf(self.atoms, atom);
    }

    /// A standalone parser uses string-pool indexes for dynamic names. The
    /// imported module's finite export roster can disambiguate such an index
    /// from a predefined atom; two different matching exports remain unknown.
    fn importedIntrinsic(self: *const FlowInterp, specifier: []const u8, atom: u16) bool {
        var imported_name = self.nameOfAtom(atom);
        if (self.atoms == null) if (self.ir_view.getString(atom)) |string_name| {
            if (imported_name) |name| {
                if (!std.mem.eql(u8, name, string_name)) return false;
            } else imported_name = string_name;
        };
        const name = imported_name orelse return false;
        return engine.builtin_modules.findIntrinsic(specifier, name) != null;
    }

    fn importedExport(self: *const FlowInterp, specifier: []const u8, atom: u16) ?ModuleExport {
        var found: ?ModuleExport = null;
        if (self.nameOfAtom(atom)) |name| if (engine.builtin_modules.findExport(specifier, name)) |resolved| {
            found = .{ .binding = resolved.binding, .func = resolved.func, .imported = atom };
        };
        if (self.atoms == null) if (self.ir_view.getString(atom)) |name| if (engine.builtin_modules.findExport(specifier, name)) |resolved| {
            const candidate_export: ModuleExport = .{ .binding = resolved.binding, .func = resolved.func, .imported = atom };
            if (found) |prior| if (!sameExport(&prior, &candidate_export)) return null;
            found = candidate_export;
        };
        return found;
    }

    fn builtinSite(atom: u16) SiteKey {
        return .{ .kind = .builtin, .node = atom, .context = 0 };
    }

    /// The native function value of a static name: it has a location, and it
    /// may be called.
    fn nativeFunction(self: *FlowInterp, atom: u16) Error!Value {
        return .{
            .origins = try self.mem().dupe(SiteKey, &.{builtinSite(try self.heapAtom(atom))}),
            .callables_top = true,
        };
    }

    /// A copy of `part` in the arena, for a `Value` to point at.
    fn hold(self: *FlowInterp, comptime T: type, part: T) Error!*const T {
        const slot = try self.mem().create(T);
        slot.* = part;
        return slot;
    }

    /// The guard that a call of `resolved` at `node` establishes.
    fn guardHere(self: *FlowInterp, node: NodeIndex, resolved: ModuleExport) Error!*const flow_evidence.Guard {
        return self.hold(flow_evidence.Guard, .{ .module = self.active_module, .node = node, .func = resolved.func.name });
    }

    fn exportValue(self: *FlowInterp, resolved: ModuleExport) Error!Value {
        var value = try self.nativeFunction(resolved.imported);
        value.native_export = try self.hold(ModuleExport, resolved);
        return value;
    }

    /// The native value of an access whose name is not known: any shared
    /// runtime object, and any function.
    fn anyNative(self: *FlowInterp) Error!Value {
        return .{
            .origins = try self.mem().dupe(SiteKey, &.{builtinSite(any_builtin)}),
            .origins_top = true,
            .callables_top = true,
        };
    }

    /// A value may be an array when it points at an array literal or at an
    /// array that a builtin made, or at anything.
    fn mayBeArray(self: *const FlowInterp, v: Value) bool {
        if (v.origins_top) return true;
        for (v.origins) |site| {
            switch (site.kind) {
                .allocated_array, .allocated_any => return true,
                .literal => {
                    if ((self.sourceView(site.context).getTag(site.node) orelse continue) == .array_literal) return true;
                },
                .function, .request, .headers, .query, .response, .response_headers, .router_result, .router_params, .capture, .module_binding, .native, .builtin => {},
            }
        }
        return false;
    }

    /// A native Result comes from a builtin that returns an `allocated_any`
    /// container. An array that a builtin returns is not one.
    fn mayBeResult(v: Value) bool {
        if (v.origins_top) return true;
        for (v.origins) |site| {
            if (site.kind == .allocated_any) return true;
        }
        return false;
    }

    /// A value may hold arbitrary native methods when it points at a shared
    /// runtime object or a native container. Request and headers prototypes
    /// have an explicit method roster, so data fields stay ordinary values.
    fn mayHoldNative(v: Value) bool {
        if (v.origins_top) return true;
        for (v.origins) |site| {
            switch (site.kind) {
                .builtin, .native => return true,
                .literal, .function, .capture, .module_binding, .allocated_array, .allocated_any, .request, .headers, .query, .response, .response_headers, .router_result, .router_params => {},
            }
        }
        return false;
    }

    /// Whether the value points at a `builtin` or `native` site, whose
    /// properties are the methods of a native object.
    fn hasNativeSite(v: Value) bool {
        for (v.origins) |site| {
            if (site.kind == .builtin or site.kind == .native) return true;
        }
        return false;
    }

    fn hasBuiltinSite(v: Value) bool {
        for (v.origins) |site| {
            if (site.kind == .builtin) return true;
        }
        return false;
    }

    /// The native value that a read of `key` through `o` adds to the cells it
    /// sees, or null. A name adds its own native function when it names a
    /// method the receiver may have. A key that is not a literal may name any
    /// method. A numeric literal names none, but still reads the properties of
    /// a native site.
    fn implicitNative(self: *FlowInterp, o: Value, key: Key) Error!?Value {
        switch (key) {
            .name => |atom| {
                // A name this table cannot spell may be any method.
                const text = self.nameOfAtom(atom) orelse return try self.anyNative();
                const method = findRow(&operation_rows, "String.prototype", text) != null or
                    (findRow(&operation_rows, "Array.prototype", text) != null and self.mayBeArray(o)) or
                    (findRow(&operation_rows, "Result.prototype", text) != null and mayBeResult(o)) or
                    mayHoldNative(o) or requestNative(o, text);
                if (!method) return null;
                return try self.nativeFunction(atom);
            },
            .dynamic => return try self.anyNative(),
            .index => {
                if (hasNativeSite(o)) return try self.anyNative();
                return null;
            },
        }
    }

    /// A scan reads elements, and the properties of a native site as well.
    fn scanNative(self: *FlowInterp, v: Value, o: Value) Error!Value {
        if (!hasNativeSite(o)) return v;
        return withNative(self.mem(), v, try self.anyNative());
    }

    /// The row of a builtin global function that an identifier names, or null.
    /// A name that the module level declares or assigns is the user's.
    fn globalFunction(self: *FlowInterp, callee: NodeIndex) Error!?struct { row: OperationRow, atom: u16 } {
        if ((self.ir_view.getTag(callee) orelse return null) != .identifier) return null;
        const binding = self.ir_view.getBinding(callee) orelse return null;
        if (binding.kind != .undeclared_global) return null;
        if (try self.moduleBinds(binding.name_atom)) return null;
        const name = self.nameOfAtom(binding.name_atom) orelse return null;
        const row = findRow(&operation_rows, "global", name) orelse findRow(&refused_rows, "global", name) orelse return null;
        return .{ .row = row, .atom = binding.name_atom };
    }

    /// The value of an undeclared global that no module declaration replaces.
    fn builtinGlobal(self: *FlowInterp, node: NodeIndex, atom: u16) Error!Value {
        const name = self.nameOfAtom(atom) orelse {
            try self.record(node, .identifier, .refused_by_strict);
            return Value.top;
        };
        if (containsString(&namespace_names, name)) {
            var namespace = Value{ .origins = try self.mem().dupe(SiteKey, &.{builtinSite(atom)}) };
            namespace.callables_top = containsString(&callable_namespaces, name);
            return namespace;
        }
        if (findRow(&operation_rows, "global", name) != null or findRow(&refused_rows, "global", name) != null) return self.nativeFunction(atom);
        // The strict checker accepts the other known globals, and no rule
        // models them. Any other name it refuses.
        const known = containsString(&known_globals.names, name);
        try self.record(node, .identifier, if (known) .no_operation_rule else .refused_by_strict);
        return Value.top;
    }

    /// The condition of `tryEmitMathBuiltin` in `parser/codegen.zig`: these
    /// calls compile to an opcode, and the code generator does not read the
    /// receiver, so a user `Math` never runs.
    fn isMathOpcode(self: *const FlowInterp, callee_tag: NodeTag, m: ir.Node.MemberExpr, args_count: u8) bool {
        if (callee_tag != .member_access and callee_tag != .optional_chain) return false;
        if ((self.ir_view.getTag(m.object) orelse return false) != .identifier) return false;
        const binding = self.ir_view.getBinding(m.object) orelse return false;
        if (binding.kind != .global and binding.kind != .undeclared_global) return false;
        if (binding.name_atom != @backingInt(object.Atom.Math)) return false;
        if (args_count == 1) {
            return m.property == @backingInt(object.Atom.floor) or
                m.property == @backingInt(object.Atom.ceil) or
                m.property == @backingInt(object.Atom.round) or
                m.property == @backingInt(object.Atom.abs);
        }
        if (args_count == 2) {
            return m.property == @backingInt(object.Atom.min) or m.property == @backingInt(object.Atom.max);
        }
        return false;
    }

    fn dispatchPropertyCallValues(self: *FlowInterp, node: NodeIndex, r: Value, key: Key, args: []const Value, st: *State) Error!Value {
        const arena = self.mem();
        // A computed key that is a string literal is a static name, and the
        // runtime reads the same property. Any other key may name a method.
        const atom = switch (key) {
            .name => |name| name,
            .index, .dynamic => {
                try self.record(node, .call, .unknown_callee);
                return Value.top;
            },
        };
        const text = self.nameOfAtom(atom) orelse {
            try self.record(node, .call, .unknown_callee);
            return Value.top;
        };
        if (r.origins_top) {
            try self.record(node, .call, .unknown_callee);
            return Value.top;
        }

        const user = try self.storedRead(st, r, key);
        const heap_name = try self.heapAtom(atom);
        for (r.origins) |site| {
            if (st.heap.get(site)) |cells| if (cells.named.get(heap_name)) |own| {
                // Runtime getProperty checks an own slot before prototypes.
                // A possible non-callable override cannot silently fall back
                // to the builtin method and certify its normal return.
                if (own.callables.len == 0 and !own.callables_top and own.native_export == null) return self.noRule(node);
            };
        }
        if (user.callables_top) {
            try self.record(node, .call, .unknown_callee);
            return Value.top;
        }

        // Decide ambiguity before any candidate can emit or merge a sink.
        // Clearing newly appended events afterwards misses an existing event
        // that a speculative candidate enlarged.
        var possible: usize = @intFromBool(user.callables.len > 0);
        possible += @intFromBool(findRow(&operation_rows, "String.prototype", text) != null);
        possible += @intFromBool(self.mayBeArray(r) and findRow(&operation_rows, "Array.prototype", text) != null);
        possible += @intFromBool(mayBeResult(r) and findRow(&operation_rows, "Result.prototype", text) != null);
        for (r.origins) |site| switch (site.kind) {
            .builtin, .native, .request, .headers, .response, .response_headers => possible += 1,
            .literal, .function, .capture, .module_binding, .allocated_array, .allocated_any, .query, .router_result, .router_params => {},
        };
        var dispatch_entry = st.*;
        if (possible != 1 or !r.callee_exact or (user.callables.len > 0 and !user.callee_exact)) dispatch_entry.path = .{ .complete = false };
        const candidate_entry = &dispatch_entry;
        var joined = Summary.bottom;
        var candidates: usize = 0;
        if (user.callables.len > 0) {
            joined = try self.runCallables(user.callables, args, candidate_entry);
            candidates += 1;
        }
        if (findRow(&operation_rows, "String.prototype", text)) |row| {
            joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
            candidates += 1;
        }
        if (self.mayBeArray(r)) {
            if (findRow(&operation_rows, "Array.prototype", text)) |row| {
                joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
                candidates += 1;
            }
        }
        if (mayBeResult(r)) {
            if (findRow(&operation_rows, "Result.prototype", text)) |row| {
                joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
                candidates += 1;
            }
        }
        for (r.origins) |site| {
            switch (site.kind) {
                .builtin => {
                    // Only a namespace has member rows. Any other shared
                    // object has no rule.
                    const scope = self.heapName(@truncate(site.node)) orelse "";
                    const found = if (containsString(&namespace_names, scope))
                        findRow(&operation_rows, scope, text) orelse findRow(&refused_rows, scope, text)
                    else
                        null;
                    const row = found orelse OperationRow{ .scope = scope, .name = text, .rule = .no_rule, .defense = .keep, .reason = "no member row" };
                    joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
                    candidates += 1;
                },
                .native => {
                    const row: OperationRow = .{ .scope = "native", .name = text, .rule = .no_rule, .defense = .keep, .reason = "a native method" };
                    joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
                    candidates += 1;
                },
                .request, .headers, .response, .response_headers => {
                    const scope = if (site.kind == .request or site.kind == .response) "Request.prototype" else "Headers.prototype";
                    if (findRow(&runtime_prototype_rows, scope, text)) |row| {
                        joined = try joinSummary(arena, joined, try self.candidate(node, candidate_entry, row, r, args));
                    } else {
                        try self.record(node, .call, .prototype_method_unmodeled);
                        joined = try joinSummary(arena, joined, .{ .value = Value.top, .state = heapState(candidate_entry) });
                    }
                    candidates += 1;
                },
                .literal, .function, .capture, .module_binding, .allocated_array, .allocated_any, .query, .router_result, .router_params => {},
            }
        }

        // The runtime fails with `NotCallable`.
        if (candidates == 0) {
            try self.record(node, .call, .no_operation_rule);
            return Value.top;
        }
        // The user candidate selects what runs only when it holds a function.
        // A value that holds none cannot be called: the runtime fails with
        // `NotCallable` and returns nothing, so its flow reaches no result.
        // A candidate that may be any function returned above.
        const selected: Flow = if (user.callables.len > 0 or user.callables_top) user.flow() else .{};
        return self.takeSummary(node, st, joined, selected);
    }

    /// Apply one builtin row to a copy of the heap and return its summary.
    fn candidate(self: *FlowInterp, node: NodeIndex, st: *const State, row: OperationRow, r: Value, args: []const Value) Error!Summary {
        var copy = heapState(st);
        const value = try self.applyRule(&copy, node, row, r, args);
        return .{ .value = value, .state = heapOnly(copy) };
    }

    /// The flow of everything `vs` can reach.
    fn deepFlow(self: *FlowInterp, st: *const State, vs: []const Value) Error!Flow {
        return (try self.reachParts(st, vs, .flow)).flow();
    }

    /// The argument at `index`, or `clean` when the call passes none.
    fn argAt(args: []const Value, index: usize) Value {
        return if (index < args.len) args[index] else Value.clean;
    }

    /// A container that a builtin makes at the call `node`. The site holds
    /// `contents` and its own self value, so a nested container has a
    /// location and a write to it lands in the site. The result is the self
    /// value with `flow`.
    fn allocate(self: *FlowInterp, st: *State, kind: SiteKind, node: NodeIndex, contents: []const Value, flow: Flow) Error!Value {
        const site: SiteKey = .{ .kind = kind, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
        const self_value = try self.siteValue(site, null);
        for (contents) |content| try self.weakWriteSite(st, site, null, content);
        try self.weakWriteSite(st, site, null, self_value);
        var out = self_value;
        const canonical = flow.canonical();
        out.labels = canonical.labels;
        out.defenses = canonical.defenses;
        out.schema_guard = canonical.schema_guard;
        out.html_guard = canonical.html_guard;
        out.witness_complete = canonical.witness_complete;
        return out;
    }

    /// The transfer of one builtin operation. `r` is the receiver, `args` the
    /// argument values, and `st` the state the operation runs in. `L` is the
    /// flow of the receiver and of everything the arguments reach, combined
    /// as data, with the defense edge of the row applied. `A` is the same flow
    /// of the arguments alone. A value that a rule moves as it is keeps its
    /// own flow.
    fn applyRule(self: *FlowInterp, st: *State, node: NodeIndex, row: OperationRow, r: Value, args: []const Value) Error!Value {
        const reached = try self.deepFlow(st, args);
        const arg_flow = row.defense.apply(reached);
        const flow = row.defense.apply(combineFlows(r.flow(), reached));
        if (row.rule == .array_push) {
            try self.notePersistentWrite(node, r);
        }
        switch (row.rule) {
            .string_scalar => return Value.flowing(flow),
            .string_split => return self.allocate(st, .allocated_array, node, &.{Value.flowing(flow)}, flow),
            .array_push => {
                try self.recordSharedWrite(node, r);
                for (args) |arg| try self.writeValue(st, r, .{ .dynamic = Value.clean }, arg);
                return Value.flowing(combineFlows(flow, try self.deepFlow(st, &.{r})));
            },
            .array_scalar => return Value.flowing(combineFlows(flow, try self.deepFlow(st, &.{r}))),
            .array_copy => return self.allocate(st, .allocated_array, node, &.{try self.readAll(st.*, r)}, flow),
            .array_to_sorted => {
                if (args.len == 0) return self.allocate(st, .allocated_array, node, &.{try self.readAll(st.*, r)}, flow);
                // The comparator may run many times per element, and it sees
                // two of them.
                // The comparator count follows the length of the receiver (see `markCallbackCount`).
                if (varyingFlow(try self.deepFlow(st, &.{r}))) self.markSite(st, node);
                const results = try self.runCallback(node, args[0], &.{ .{ .elements = r }, .{ .elements = r } }, st);
                self.markControlOpt(st, node, results);
                const sorted = withFlow(try self.readAll(st.*, r), resultFlow(results));
                return self.allocate(st, .allocated_array, node, &.{sorted}, flow);
            },
            .array_map => {
                const results = try self.runCallback(node, argAt(args, 0), &.{ .{ .elements = r }, .{ .structure = r }, .{ .itself = r } }, st);
                return self.allocate(st, .allocated_array, node, &.{results orelse Value.clean}, flow);
            },
            .array_filter => {
                const results = try self.runCallback(node, argAt(args, 0), &.{ .{ .elements = r }, .{ .structure = r }, .{ .itself = r } }, st);
                self.markControlOpt(st, node, results);
                // The predicate decides which elements stay, so its flow
                // reaches each one. The receiver is read after the loop, which
                // sees what the callback wrote.
                const kept = withFlow(try self.readAll(st.*, r), resultFlow(results));
                return self.allocate(st, .allocated_array, node, &.{kept}, flow);
            },
            .array_find => {
                const results = try self.runCallback(node, argAt(args, 0), &.{ .{ .elements = r }, .{ .structure = r }, .{ .itself = r } }, st);
                self.markControlOpt(st, node, results);
                const kept = withFlow(try self.readAll(st.*, r), resultFlow(results));
                return withFlow(kept, flow);
            },
            .array_test => {
                const results = try self.runCallback(node, argAt(args, 0), &.{ .{ .elements = r }, .{ .structure = r }, .{ .itself = r } }, st);
                self.markControlOpt(st, node, results);
                const decided = combineFlows(try self.deepFlow(st, &.{r}), resultFlow(results));
                return Value.flowing(combineFlows(flow, decided));
            },
            .array_reduce => {
                const initial = if (args.len > 1) args[1] else try self.readAll(st.*, r);
                const results = try self.runCallback(
                    node,
                    argAt(args, 0),
                    &.{ .{ .acc = initial }, .{ .elements = r }, .{ .structure = r }, .{ .itself = r } },
                    st,
                );
                return withFlow((try joinOpt(self.mem(), initial, results)) orelse initial, flow);
            },
            .deep_scalar => return Value.flowing(arg_flow),
            .nondeterministic => return Value.labelled(.{ .nondeterministic = true }),
            .parsed, .range => return self.allocate(st, .allocated_any, node, &.{Value.flowing(arg_flow)}, arg_flow),
            .object_keys => return self.allocate(st, .allocated_array, node, &.{Value.flowing(arg_flow)}, flow),
            .object_values => return self.allocate(st, .allocated_array, node, &.{try self.readAll(st.*, argAt(args, 0))}, flow),
            .object_entries => return self.allocate(
                st,
                .allocated_array,
                node,
                &.{ try self.readAll(st.*, argAt(args, 0)), Value.flowing(arg_flow) },
                flow,
            ),
            .response_static => return self.makeResponse(st, node, row, args),
            .fetch_sync => {
                var origin: ?flow_evidence.Origin = null;
                if (st.path.complete) {
                    const index: u32 = @intCast(st.path.io_calls.len);
                    const calls = try self.mem().alloc(counterexample.TrackedIoCall, st.path.io_calls.len + 1);
                    @memcpy(calls[0..st.path.io_calls.len], st.path.io_calls);
                    calls[index] = .{ .module = "http", .func = "fetchSync", .returns = .object };
                    st.path.io_calls = calls;
                    origin = .{ .module = "http", .func = "fetchSync", .returns = .object, .call_index = index, .ok_record = true };
                }
                try self.observeEgress(node, st, args);
                const source = engine.builtin_modules.findExport("zttp:fetch", "fetch") orelse return self.noRule(node);
                var response = try self.makeFetchResponse(st, node, .{ .binding = source.binding, .func = source.func, .imported = 0 });
                if (origin) |call| response.io_origin = try self.hold(flow_evidence.Origin, call);
                if (origin != null) response.io_view = try self.watchSchema(st, response, null);
                return response;
            },
            .log => {
                try self.observeSink(node, st, .log, reached);
                return Value.clean;
            },
            .vnode => return self.allocate(st, .allocated_any, node, &.{try self.reach(st, args)}, arg_flow),
            .render => {
                // A component runs later and writes `props`, which this
                // analysis does not follow.
                const read = try self.reach(st, &.{argAt(args, 0)});
                if (read.callables_top or read.callables.len > 0) return self.noRule(node);
                return Value.flowing(row.defense.apply(read.flow()));
            },
            .hole => {
                // The call never returns, as a P4 call whose callee has no
                // completion. The bindings stay readable for the rest of the
                // expression.
                st.reachable = false;
                return Value.clean;
            },
            .request_text, .request_json => {
                const request = if (std.mem.eql(u8, row.scope, "global")) argAt(args, 0) else r;
                const body = try self.storedRead(st, request, .{ .name = @backingInt(object.Atom.body) });
                const body_flow = row.defense.apply((try self.deepFlow(st, &.{body})));
                if (row.rule == .request_text) return Value.flowing(body_flow);
                return self.allocate(st, .allocated_any, node, &.{Value.flowing(body_flow)}, body_flow);
            },
            .header_get, .header_has, .header_delete => {
                const header_key = try self.prototypeKey(node, argAt(args, 0));
                if (row.rule == .header_delete) try self.notePersistentWrite(node, r);
                const read = try self.readHeader(st, r, header_key);
                if (row.rule == .header_get) return read;
                // has/delete return a boolean derived from the selected field.
                // A weak allocation site cannot forget earlier header values.
                return Value.flowing(read.flow());
            },
            .header_write => {
                const header_key = try self.prototypeKey(node, argAt(args, 0));
                try self.notePersistentWrite(node, r);
                try self.writeHeader(st, r, header_key, argAt(args, 1));
                // Both set and append return undefined, independently of input.
                return Value.clean;
            },
            .no_rule => return self.noRule(node),
        }
    }

    /// An operation with no rule: unresolved, and anything.
    fn noRule(self: *FlowInterp, node: NodeIndex) Error!Value {
        try self.record(node, .call, .no_operation_rule);
        return Value.top;
    }

    /// A write into the receiver of an array method. A shared runtime object
    /// is shared by every request, so a write into one is module state.
    fn recordSharedWrite(self: *FlowInterp, node: NodeIndex, r: Value) Error!void {
        if (hasBuiltinSite(r) and !self.persistent_globals) try self.record(node, .call, .module_state_unmodeled);
    }

    // --- persistent-write events ---

    /// Whether a write to `site` changes state that outlives the request. A
    /// module binding and a shared runtime object always do. A function made
    /// by module initialization does too, because a module-level name resolves
    /// to it without a stored cell. Any other site does when the entry state of
    /// the pass holds it: it is then reachable from a module binding, a
    /// builtin, or a capture cell that a stored closure reads.
    fn sitePersists(entry: *const State, site: SiteKey) bool {
        return switch (site.kind) {
            .module_binding, .builtin => true,
            .function => site.phase == .initialization or entry.heap.contains(site),
            .literal, .request, .headers, .query, .response, .response_headers, .router_result, .router_params, .capture, .allocated_array, .allocated_any, .native => entry.heap.contains(site),
        };
    }

    /// Record a program write through `target`, the receiver of an assignment
    /// or of a mutating method, when it reaches persistent state. A target with
    /// an unknown origin lands in `top_cell`, which any receiver may be.
    fn notePersistentWrite(self: *FlowInterp, node: NodeIndex, target: Value) Error!void {
        const entry = self.pass_entry orelse return;
        var persists = target.origins_top;
        for (target.origins) |site| persists = persists or sitePersists(entry, site);
        if (persists) try self.appendPersistentWrite(node);
    }

    /// Record a program write to a module binding during a request pass.
    fn notePersistentGlobalWrite(self: *FlowInterp, node: NodeIndex) Error!void {
        if (self.pass_entry == null) return;
        try self.appendPersistentWrite(node);
    }

    /// The function node of the handler that the run analyzes: the function
    /// expression, not the declaration that names it.
    fn handlerFunctionRef(self: *const FlowInterp) FunctionRef {
        const tag = self.ir_view.getTag(self.root_entry_node) orelse unknown_tag;
        if (tag == .function_decl or tag == .var_decl) {
            if (self.ir_view.getVarDecl(self.root_entry_node)) |declaration| {
                if (declaration.init != null_node) return .{ .module = 0, .node = declaration.init };
            }
        }
        return .{ .module = 0, .node = self.root_entry_node };
    }

    /// Append the event unless an equal one exists. Passes and candidate
    /// dispatch visit one write many times.
    fn appendPersistentWrite(self: *FlowInterp, node: NodeIndex) Error!void {
        const depth = self.activations.items.len + 1;
        const handler = self.handlerFunctionRef();
        for (self.persistent_writes.items) |known| {
            if (known.node != node or known.module != self.active_module or known.stack.len != depth) continue;
            var same = known.stack[0].module == handler.module and known.stack[0].node == handler.node;
            for (known.stack[1..], self.activations.items) |entry, activation| {
                const ref = self.functionRef(activation.func) orelse unreachable;
                same = same and entry.module == ref.module and entry.node == ref.node;
            }
            if (same) return;
        }
        const stack = try self.mem().alloc(FunctionRef, depth);
        stack[0] = handler;
        for (stack[1..], self.activations.items) |*slot, activation| {
            // `invoke` refused any function without a reference before it
            // pushed this activation.
            slot.* = self.functionRef(activation.func) orelse unreachable;
        }
        try self.persistent_writes.append(self.mem(), .{ .node = node, .module = self.active_module, .stack = stack });
    }

    /// Record the labels of the key and the credential of a verifier call. A
    /// second visit of the call adds its labels to the first.
    fn noteVerifierCall(self: *FlowInterp, node: NodeIndex, verifier: mb.Verifier, args: []const Value, st: *const State) Error!void {
        const key = (try self.deepFlow(st, &.{argAt(args, verifier.key_arg)})).labels;
        const credential = (try self.deepFlow(st, &.{argAt(args, verifier.credential_arg)})).labels;
        for (self.verifier_calls.items) |*known| {
            if (known.node != node or known.module != self.active_module) continue;
            known.key = LabelSet.mergeValues(known.key, key);
            known.credential = LabelSet.mergeValues(known.credential, credential);
            return;
        }
        try self.verifier_calls.append(self.mem(), .{ .node = node, .module = self.active_module, .key = key, .credential = credential });
    }

    // --- virtual-module exports (P5b) ---

    /// The export that a callee identifier names, or null. A local binding of
    /// the same name has its own binding kind and never reaches the lookup.
    fn exportCallee(self: *FlowInterp, callee: NodeIndex) Error!?ModuleExport {
        if ((self.ir_view.getTag(callee) orelse return null) != .identifier) return null;
        const binding = self.ir_view.getBinding(callee) orelse return null;
        if (binding.kind != .global) return null;
        return self.moduleExport(binding.name_atom);
    }

    /// Whether an export's result differs between runs of the same request.
    /// `mb.exportVaries` decides it from the binding: a clock, a random
    /// source, the network, or stored data. An explicit empty capability list
    /// does not inherit the module's. Effect inference reads the same rule.
    fn readsVaryingSource(resolved: ModuleExport) bool {
        return mb.exportVaries(resolved.binding, resolved.func);
    }

    /// Whether `haystack` holds `needle`, ignoring ASCII case.
    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len > haystack.len) return false;
        var start: usize = 0;
        while (start + needle.len <= haystack.len) : (start += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
        }
        return false;
    }

    fn literalIndex(self: *FlowInterp) std.mem.Allocator.Error!*const literal_node.Index {
        if (self.literal_indexes.getPtr(self.ir_view.store)) |found| return found;
        const built = try literal_node.Index.build(self.mem(), self.ir_view);
        const entry = try self.literal_indexes.getOrPut(self.mem(), self.ir_view.store);
        entry.value_ptr.* = built;
        return entry.value_ptr;
    }

    /// The labels an export declares for its result. `env` from `zttp:env`
    /// with a literal name gives `config` only when `env_public` lists that
    /// exact name (case-sensitive) and keeps the declared `secret` otherwise,
    /// so a name the policy does not vouch for is never trusted by its
    /// spelling (D-014). A name that is not a literal keeps the declared
    /// labels. The `validated` bit is never kept: no value carries it, and the
    /// defense of the result comes from `defense_sources`.
    fn declaredLabels(self: *FlowInterp, resolved: ModuleExport, c: ir.Node.CallExpr) Error!LabelSet {
        const declared = resolved.func.return_labels.without(.{ .validated = true });
        if (!std.mem.eql(u8, resolved.binding.specifier, "zttp:env") or
            !std.mem.eql(u8, resolved.func.name, "env") or c.args_count == 0) return declared;
        const arg = self.ir_view.getListIndex(c.args_start, 0);
        const literals = try self.literalIndex();
        const name = literals.string(self.ir_view, arg) orelse return declared;
        for (self.env_public) |public_name| {
            if (std.mem.eql(u8, public_name, name)) return .{ .config = true };
        }
        return declared;
    }

    /// Whether an export's declassification holds at this call (D14, D-015).
    /// The bounding argument must be an integer literal in
    /// `0..declassify_bound_max`: an omitted bound, a float, a negative number,
    /// and a larger number all refuse. Every other argument must be an
    /// unmodified source value (`exactFor`), because a slice, a concatenation,
    /// or any other transformation of a secret is a different value and
    /// several bounded calls over slices would reveal all of it. The call also
    /// reads no object and no function, which a declassified summary could not
    /// keep.
    fn declassifies(self: *const FlowInterp, resolved: ModuleExport, c: ir.Node.CallExpr, read: Value, values: []const Value) bool {
        const bound = resolved.func.declassify_bound_arg orelse return false;
        const max = resolved.func.declassify_bound_max orelse return false;
        if (read.origins.len > 0 or read.callables.len > 0 or read.origins_top or read.callables_top) return false;
        if (bound >= c.args_count) return false;
        const arg = self.ir_view.getListIndex(c.args_start, bound);
        if ((self.ir_view.getTag(arg) orelse return false) != .lit_int) return false;
        const literal = self.ir_view.getIntValue(arg) orelse return false;
        if (literal < 0 or literal > max) return false;
        for (values, 0..) |value, i| {
            if (i != bound and !exactFor(value)) return false;
        }
        return true;
    }

    /// Whether the call of `resolved` yields an unmodified source value: the
    /// result of an export that only reads a labelled source (`env` with its
    /// declared secret), not one that derives its result from its arguments,
    /// declassifies, runs a callback, or returns a container. An argument
    /// that carries a declassifiable label or points at an object or function
    /// disqualifies the call.
    fn yieldsSource(self: *FlowInterp, resolved: ModuleExport, c: ir.Node.CallExpr, args: []const Value) Error!bool {
        if (!exportYieldsSource(resolved) or !(try self.declaredLabels(resolved, c)).hasAny(declassifiable)) return false;
        for (args) |arg| {
            if (arg.labels.hasAny(declassifiable) or arg.origins.len > 0 or arg.origins_top or arg.callables.len > 0 or arg.callables_top) return false;
        }
        return true;
    }

    /// A call of an imported export. The binding says what the result is
    /// labelled, and nothing more: it cannot say which argument is a callback
    /// or which one the result aliases. So the call reads everything the
    /// arguments reach (`R`), runs every function in `R` as a callback of
    /// unknown shape, and returns a container that may be, or hold, any of it.
    /// The seven exports in `callback_exports` run only their callback.
    ///
    /// The result has no defense, because the binding cannot say that an
    /// export leaves the characters of its input alone. The exports in
    /// `defense_sources` are the exception: a row that establishes a defense
    /// builds the result from the labels of the call and the defenses of `R`
    /// minus what the row removes, plus what it establishes. The result of
    /// such a row holds no origin, callable, or flag of `R`. The callback
    /// results lose their defenses in every case, because an export may
    /// transform them or choose among them. Nothing here removes a label.
    fn applyExportCall(self: *FlowInterp, node: NodeIndex, c: ir.Node.CallExpr, resolved: ModuleExport, args: []const Value, st: *State) Error!Value {
        self.observed_sources = LabelSet.mergeValues(self.observed_sources, try self.declaredLabels(resolved, c));
        if (resolved.func.verifies) |verifier| try self.noteVerifierCall(node, verifier, args, st);
        var origin: ?flow_evidence.Origin = null;
        // Replay-pure exports run for real. Stubbing them would erase
        // callback I/O and the runtime brands of native Dict/Bytes values.
        if (st.path.complete and resolved.func.traceable and !resolved.func.replay_pure) {
            const index: u32 = @intCast(st.path.io_calls.len);
            const calls = try self.mem().alloc(counterexample.TrackedIoCall, st.path.io_calls.len + 1);
            @memcpy(calls[0..st.path.io_calls.len], st.path.io_calls);
            calls[index] = .{ .module = resolved.binding.name, .func = resolved.func.name, .returns = resolved.func.returns };
            st.path.io_calls = calls;
            origin = .{ .module = resolved.binding.name, .func = resolved.func.name, .returns = resolved.func.returns, .call_index = index, .ok_record = try ok_record_mod.isOkRecordExport(self.mem(), resolved.func) };
        }
        var result = try self.evalExportValues(node, c, resolved, args, st);
        result.io_origin = if (origin) |call| try self.hold(flow_evidence.Origin, call) else null;
        result.source_exact = try self.yieldsSource(resolved, c, args);
        if (resolved.func.replay_pure and resolved.func.returns == .result and resolved.func.failure_severity != .none) result.witness_complete = false;
        if (origin != null and result.origins.len > 0) result.io_view = try self.watchSchema(st, result, null);
        return result;
    }

    fn evalExportValues(self: *FlowInterp, node: NodeIndex, c: ir.Node.CallExpr, resolved: ModuleExport, values: []const Value, st: *State) Error!Value {
        const arena = self.mem();
        if (std.mem.eql(u8, resolved.binding.specifier, "zttp:collections")) {
            if (std.mem.eql(u8, resolved.func.name, "dictEntries")) {
                const read = withoutDefenses(try self.reach(st, values));
                // The runtime makes arrays of [key,value] pairs. Entry values
                // are data; these constructors never invoke them as callbacks.
                return self.allocate(st, .allocated_array, node, &.{read}, read.flow());
            }
            if (std.mem.eql(u8, resolved.func.name, "dictFromEntries")) {
                const read = withoutDefenses(try self.reach(st, values));
                const dict_site: SiteKey = .{ .kind = .literal, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
                const result_site: SiteKey = .{ .kind = .allocated_any, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
                try self.weakWriteSite(st, dict_site, null, read);
                const dict = try self.siteValue(dict_site, null);
                try self.weakWriteSite(st, result_site, @backingInt(object.Atom.value), dict);
                try self.weakWriteSite(st, result_site, @backingInt(object.Atom.ok), Value.flowing(read.flow()));
                try self.weakWriteSite(st, result_site, try self.atomOf("error", 0), Value.flowing(read.flow()));
                return self.siteValue(result_site, null);
            }
        }

        if (std.mem.eql(u8, resolved.binding.specifier, "zttp:validate") and std.mem.eql(u8, resolved.func.name, "validateObject")) {
            var payload = argAt(values, 1);
            payload.schema_view = try self.watchSchema(st, payload, try self.guardHere(node, resolved));
            const site: SiteKey = .{ .kind = .allocated_any, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
            try self.weakWriteSite(st, site, @backingInt(object.Atom.value), payload);
            const flow = try self.deepFlow(st, &.{argAt(values, 1)});
            try self.weakWriteSite(st, site, @backingInt(object.Atom.ok), Value.flowing(.{ .labels = flow.labels }));
            try self.weakWriteSite(st, site, try self.atomOf("error", 0), Value.flowing(.{ .labels = flow.labels }));
            return self.siteValue(site, null);
        }

        if (std.mem.eql(u8, resolved.binding.specifier, "zttp:router") and std.mem.eql(u8, resolved.func.name, "routerMatch")) {
            // The route operands choose the handler, so a varying operand is a control decision.
            if (varyingFlow(try self.deepFlow(st, values))) self.markSite(st, node);
            const routes = argAt(values, 0);
            const handler = try self.storedRead(st, routes, .index);
            if (handler.callables_top or routes.origins_top) try self.record(node, .call, .unknown_callee);
            const match_site: SiteKey = .{ .kind = .router_result, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
            const params_site: SiteKey = .{ .kind = .router_params, .node = node, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
            const params = try self.siteValue(params_site, null);
            try self.weakWriteSite(st, params_site, null, Value.labelled(.{ .user_input = true }));
            try self.weakWriteSite(st, match_site, try self.atomOf("handler", 0), handler);
            try self.weakWriteSite(st, match_site, try self.atomOf("params", 0), params);
            // The method/path choose a handler; routerMatch invokes none and
            // does not copy the request into its wrapper or callback value.
            return self.siteValue(match_site, null);
        }
        if (std.mem.eql(u8, resolved.binding.specifier, "zttp:log")) {
            try self.observeSink(node, st, .log, try self.deepFlow(st, values));
        }
        if (std.mem.eql(u8, resolved.binding.specifier, "zttp:fetch") and
            (std.mem.eql(u8, resolved.func.name, "fetch") or std.mem.eql(u8, resolved.func.name, "fetchWithRetry")))
        {
            try self.observeEgress(node, st, values);
            return self.makeFetchResponse(st, node, resolved);
        }

        const read = try self.reach(st, values);
        // The labels an export declassifies leave what it read, not what it
        // declares, and they leave the summary too, so no later read of the
        // result restores them.
        const declassified = self.declassifies(resolved, c, read, values);
        const input = if (declassified) read.labels.without(resolved.func.declassifies) else read.labels;
        var labels = LabelSet.mergeValues(input, try self.declaredLabels(resolved, c));
        if (readsVaryingSource(resolved)) labels.nondeterministic = true;
        // The defenses of the result come from the source table and nowhere
        // else. A source row builds the result from the labels of the call,
        // with no origin, callable, or flag.
        var held = if (declassified) Value.labelled(labels) else read;
        held.defenses = .{};
        held.schema_guard = null;
        held.html_guard = null;
        if (findDefenseSource(&defense_sources, resolved.binding.specifier, resolved.func.name)) |source| {
            if (!source.establishes.isEmpty()) {
                held = Value.flowing(.{ .labels = labels, .defenses = source.outcome(read.defenses), .witness_complete = read.witness_complete });
                held.schema_guard = if (source.establishes.schema_checked) try self.guardHere(node, resolved) else if (source.keeps.schema_checked) read.schema_guard else null;
                held.html_guard = if (source.establishes.html_escaped) try self.guardHere(node, resolved) else if (source.keeps.html_escaped) read.html_guard else null;
            }
        }

        // An export with a precise row calls the function in its argument 1.
        // Any other export may call each function the arguments reach, and a
        // function that the analysis cannot name may be anything.
        var results: ?Value = null;
        if (findCallbackExport(&callback_exports, resolved.binding.specifier, resolved.func.name)) |row| {
            results = try self.exportCallback(node, row.shape, values, st);
            if (row.shape == .payload and varyingFlow(try self.deepFlow(st, &.{argAt(values, 0)}))) self.markSite(st, node);
            if (std.mem.eql(u8, resolved.func.name, "dictFilter") or std.mem.eql(u8, resolved.func.name, "andThen") or std.mem.eql(u8, resolved.func.name, "orElse")) self.markControlOpt(st, node, results);
        } else {
            if (read.callables_top) try self.record(node, .call, .unknown_callee);
            if (read.callables.len > 0) {
                results = try self.runCallbackLoop(node, read, .{ .presumed = values }, st);
            }
        }
        if (results) |passed| results = withoutDefenses(passed);

        // The declared primitive return shape cannot carry object aliases or
        // callbacks. Retaining an invented container here made an env string
        // fail mask's primitive-input bound and polluted unrelated callers.
        switch (resolved.func.returns) {
            .boolean, .number, .string, .undefined, .optional_string, .optional_number => {
                var primitive: Flow = .{ .labels = labels, .defenses = held.defenses, .schema_guard = held.schema_guard, .html_guard = held.html_guard, .witness_complete = held.witness_complete };
                if (results) |passed| primitive = combineFlows(primitive, try self.deepFlow(st, &.{passed}));
                return Value.flowing(primitive);
            },
            .object, .unknown, .optional_object, .result, .result_list, .result_fn, .dict, .bytes => {},
        }

        var contents: std.ArrayList(Value) = .empty;
        try contents.append(arena, held);
        if (results) |passed| try contents.append(arena, passed);
        const container = try self.allocate(st, .allocated_any, node, contents.items, .{ .labels = labels, .defenses = held.defenses, .schema_guard = held.schema_guard, .html_guard = held.html_guard, .witness_complete = held.witness_complete });

        // The result keeps every origin, callable, and flag of what the call
        // read and of what the callbacks returned: an export can hand back an
        // argument, a value stored in one, or a callback result.
        var shown = held;
        shown.labels = labels;
        var out = try joinValue(arena, shown, container);
        if (results) |passed| out = try joinValue(arena, out, passed);
        // A container or a callback result is no source value.
        out.source_exact = false;

        // No native export writes into an argument today. The write keeps a
        // future one sound, at the cost of mixing the containers of one call.
        try self.writeValue(st, read, .{ .dynamic = Value.clean }, out);
        return out;
    }

    /// One parameter of a callback, computed from the loop head on each pass.
    const Param = union(enum) {
        /// The accumulator: its initial value joined with every result so far.
        acc: Value,
        /// Every element of the value, read at the head.
        elements: Value,
        /// The labels of everything the value reaches at the head, and no
        /// defense. The key of a dictionary entry takes this form.
        deep: Value,
        /// The position of an element in the value: the labels of everything
        /// the value reaches at the head, and no defense. A receiver built
        /// from request data has a length that the data decides, so the index
        /// carries what the cells carry (R1).
        structure: Value,
        /// The value itself.
        itself: Value,
    };

    /// What a callback loop passes on each pass.
    const LoopParams = union(enum) {
        /// A presumed call: every parameter of the callee is everything that
        /// these arguments reach in the loop head, joined with the results so
        /// far.
        presumed: []const Value,
        /// A precise call: the parameters, in order.
        precise: []const Param,
    };

    /// The number of parameters of the function at `func_node`, or 0 when the
    /// node is no function (`invoke` records that case).
    fn paramCount(self: *const FlowInterp, func_node: NodeIndex) usize {
        const ref = self.functionRef(func_node) orelse return 0;
        const view = self.sourceView(ref.module);
        const tag = view.getTag(ref.node) orelse return 0;
        if (tag != .function_expr and tag != .arrow_function) return 0;
        const function = view.getFunction(ref.node) orelse return 0;
        return function.params_count;
    }

    /// The arguments of one pass for the callback at `func_node`.
    fn loopArgs(self: *FlowInterp, params: LoopParams, func_node: NodeIndex, head: *const State, results: ?Value) Error![]const Value {
        const arena = self.mem();
        switch (params) {
            .presumed => |args| {
                const every = try joinOpt(arena, try self.reach(head, args), results) orelse Value.clean;
                const vector = try arena.alloc(Value, self.paramCount(func_node));
                @memset(vector, every);
                return vector;
            },
            .precise => |list| {
                const vector = try arena.alloc(Value, list.len);
                for (list, vector) |param, *slot| slot.* = try self.paramValue(head, param, results);
                return vector;
            },
        }
    }

    /// The value of `param` in the loop head, with the results of the passes
    /// so far (null before the first).
    fn paramValue(self: *FlowInterp, head: *const State, param: Param, results: ?Value) Error!Value {
        switch (param) {
            .acc => |initial| return (try joinOpt(self.mem(), initial, results)) orelse initial,
            .elements => |source| return self.readAll(head.*, source),
            .deep, .structure => |source| return Value.labelled((try self.deepFlow(head, &.{source})).labels),
            .itself => |v| return v,
        }
    }

    /// The flow of the callback results so far, or no flow before the first.
    fn resultFlow(results: ?Value) Flow {
        return (results orelse return .{}).flow();
    }

    /// Run the callback `f` of the operation at `node` as a precise loop. A
    /// callback that holds no function, or that may be any function, is
    /// recorded, and the result is `top`. A null result means that no callback
    /// completes.
    fn runCallback(self: *FlowInterp, node: NodeIndex, f: Value, params: []const Param, st: *State) Error!?Value {
        if (f.callables_top) {
            try self.record(node, .call, .unknown_callee);
            return Value.top;
        }
        if (f.callables.len == 0) {
            try self.record(node, .call, .no_operation_rule);
            return Value.top;
        }
        return self.runCallbackLoop(node, f, .{ .precise = params }, st);
    }

    /// The precise callback of an export (argument 1). The results join the
    /// call's summary and value, and `dictFold` returns its accumulator, which
    /// is the initial value joined with every result.
    fn exportCallback(self: *FlowInterp, node: NodeIndex, shape: CallbackShape, args: []const Value, st: *State) Error!?Value {
        const source = argAt(args, 0);
        const f = argAt(args, 1);
        switch (shape) {
            .dict_entries => return self.runCallback(node, f, &.{ .{ .elements = source }, .{ .deep = source } }, st),
            .dict_fold => {
                const initial = argAt(args, 2);
                const results = try self.runCallback(
                    node,
                    f,
                    &.{ .{ .acc = initial }, .{ .elements = source }, .{ .deep = source } },
                    st,
                );
                return try joinOpt(self.mem(), initial, results);
            },
            .payload => return self.runCallback(node, f, &.{.{ .elements = source }}, st),
        }
    }

    /// The callback count follows the length of the receiver, and a reduce chooses
    /// between its initial value and its results by that length. A receiver whose elements or
    /// structure vary between requests sets `varying_control`. The mark is not a data label (D9).
    fn markCallbackCount(self: *FlowInterp, node: NodeIndex, st: *State, params: LoopParams) Error!void {
        switch (params) {
            .presumed => |args| self.markControl(st, node, try self.reach(st, args)),
            .precise => |list| for (list) |param| switch (param) {
                .structure, .deep => |source| if (varyingFlow(try self.deepFlow(st, &.{source}))) self.markSite(st, node),
                .acc, .elements, .itself => {},
            },
        }
    }

    /// A callback loop: run every function of `f` as a callback until the loop
    /// head and the result set stop changing, and return the result set (null
    /// when no callback completes).
    ///
    /// The head starts as the state before the loop and includes it at the end,
    /// because a callback can run zero times. Each pass computes the arguments
    /// from the head, so a callback that writes what a later pass reads is seen.
    /// A callback runs as a P4 callee from the head, and the join of every
    /// callee state is the next head (`heap` and `top_cell` only, because the
    /// caller's bindings are out of scope for a callback). Each callee value
    /// joins the result set with the labels of `f`: a callback chosen through
    /// a labelled value is selected by that value. Convergence is checked
    /// before the cap, so a loop that converges on the last permitted pass has
    /// converged, and the cap records `fixpoint_limit`.
    fn runCallbackLoop(self: *FlowInterp, node: NodeIndex, f: Value, params: LoopParams, st: *State) Error!?Value {
        const arena = self.mem();
        const cap = @max(self.max_loop_passes, 1);
        try self.markCallbackCount(node, st, params);
        var head = heapState(st);
        head.path.complete = false;
        var results: ?Value = null;
        var pass: u32 = 0;
        while (true) : (pass +|= 1) {
            var next = head;
            var next_results = results;
            for (f.callables) |func_node| {
                const args = try self.loopArgs(params, func_node, &head, results);
                const summary = try self.invoke(func_node, args, &head);
                next = try joinStates(arena, next, summary.state);
                if (summary.value) |returned| {
                    next_results = try joinOpt(arena, next_results, withFlow(returned, f.flow()));
                }
            }
            if (stateEql(next, head) and optValueEql(next_results, results)) break;
            head = next;
            results = next_results;
            if (pass +| 1 >= cap) {
                try self.record(node, .call, .fixpoint_limit);
                break;
            }
        }
        st.heap = head.heap;
        st.top_cell = head.top_cell;
        st.path = head.path;
        if (st.varying_control == null) st.varying_control = head.varying_control;
        return results;
    }

    // --- reach (P5) ---

    /// The state of one `reach` walk: the join so far, the sites already
    /// queued, and whether the walk has swept the whole heap. The join holds no
    /// origin and no callable: a merge at each value would copy the whole list.
    const Reach = struct {
        state: *const State,
        parts: ReachParts,
        joined: Value = .{},
        /// The origins and callables of each joined value, with repeats.
        origins: std.ArrayList(SiteKey) = .empty,
        callables: std.ArrayList(NodeIndex) = .empty,
        seen: std.AutoHashMapUnmanaged(SiteKey, void) = .empty,
        queue: std.ArrayList(SiteKey) = .empty,
        swept: bool = false,
    };

    /// What the caller of a `reach` walk reads of its result.
    const ReachParts = enum { flow, all };

    fn joinReached(self: *FlowInterp, walk: *Reach, v: Value) Error!void {
        var bare = v;
        bare.origins = &.{};
        bare.callables = &.{};
        // Each callable differs from the empty selection that the walk starts with.
        bare.callee_exact = v.callee_exact and v.callables.len == 0;
        walk.joined = try unionValue(self.mem(), walk.joined, bare);
        if (walk.parts == .flow) return;
        try walk.origins.appendSlice(self.mem(), v.origins);
        try walk.callables.appendSlice(self.mem(), v.callables);
    }

    fn reachValue(self: *FlowInterp, walk: *Reach, v: Value) Error!void {
        if (v.schema_view) |view| {
            if (schemaValid(walk.state, view.*)) {
                var raw = v;
                raw.schema_view = null;
                var checked = try self.reachParts(walk.state, &.{raw}, walk.parts);
                if (checked.flow().exposed()) {
                    checked.defenses.schema_checked = true;
                    checked.schema_guard = view.guard;
                }
                return self.joinReached(walk, checked);
            }
        }
        try self.joinReached(walk, v);
        for (v.origins) |site| try self.reachSite(walk, site);
    }

    /// A capture cell is not an object, so no walk follows one.
    fn reachSite(self: *FlowInterp, walk: *Reach, site: SiteKey) Error!void {
        if (site.kind == .capture) return;
        const slot = try walk.seen.getOrPut(self.mem(), site);
        if (slot.found_existing) return;
        try walk.queue.append(self.mem(), site);
    }

    fn reachCells(self: *FlowInterp, walk: *Reach, cells: Cells) Error!void {
        var it = cells.named.iterator();
        while (it.next()) |held| try self.reachValue(walk, held.value_ptr.*);
        if (cells.summary) |summary| try self.reachValue(walk, summary);
    }

    /// The join of every value reachable from `vs`: the values, every cell of
    /// every origin they name, transitively, the cells of unnamed writes, and
    /// the native value of each `builtin` and `native` origin. A value that
    /// may point anywhere reaches every cell of the heap.
    fn reach(self: *FlowInterp, st: *const State, vs: []const Value) Error!Value {
        return self.reachParts(st, vs, .all);
    }

    fn reachParts(self: *FlowInterp, st: *const State, vs: []const Value, parts: ReachParts) Error!Value {
        var walk: Reach = .{ .state = st, .parts = parts };
        for (vs) |v| try self.reachValue(&walk, v);
        try self.reachCells(&walk, st.top_cell);
        var next: usize = 0;
        while (true) {
            while (next < walk.queue.items.len) : (next += 1) {
                const site = walk.queue.items[next];
                if (st.heap.get(site)) |cells| try self.reachCells(&walk, cells);
                if (site.kind == .builtin or site.kind == .native) try self.reachValue(&walk, try self.anyNative());
            }
            if (!walk.joined.origins_top or walk.swept) break;
            walk.swept = true;
            var it = st.heap.iterator();
            while (it.next()) |held| try self.reachSite(&walk, held.key_ptr.*);
        }
        walk.joined.origins = try flow_value.canonicalSlice(SiteKey, self.mem(), walk.origins.items, SiteKey.order);
        walk.joined.callables = try flow_value.canonicalSlice(NodeIndex, self.mem(), walk.callables.items, flow_value.nodeOrder);
        return walk.joined;
    }

    /// Run `func_node` with `args` from the caller's state `st`. A function that
    /// is already being analyzed is a recursive call and uses that
    /// activation's summary.
    fn invoke(self: *FlowInterp, func_node: NodeIndex, args: []const Value, st: *const State) Error!Summary {
        const previous_allocation = self.allocation_context;
        self.allocation_context = self.current_call_node;
        defer self.allocation_context = previous_allocation;
        const ref = self.functionRef(func_node) orelse {
            try self.record(0, .call, .unknown_callee);
            return .{ .value = Value.top, .state = heapState(st) };
        };
        const saved = self.enterModule(ref.module);
        defer self.leaveModule(saved);
        const tag = self.ir_view.getTag(ref.node) orelse unknown_tag;
        const function = (if (tag == .function_expr or tag == .arrow_function)
            self.ir_view.getFunction(ref.node)
        else
            null) orelse {
            _ = try self.missing(ref.node);
            return .{ .value = Value.top, .state = heapState(st) };
        };
        const fitted = try self.fitArgs(function, args);
        var i = self.activations.items.len;
        while (i > 0) {
            i -= 1;
            if (self.activations.items[i].func == func_node) return self.recurse(i, fitted, st);
        }
        return self.runActivation(func_node, tag, function, fitted, st);
    }

    /// A call of a function that is being analyzed. The call feeds its
    /// arguments and heap into the activation's pending input and returns the
    /// summary of the finished passes, with the caller's heap joined in. While
    /// no pass has finished, the summary is bottom and so is the state after
    /// the call: the activation is rerun when its summary grows.
    fn recurse(self: *FlowInterp, index: usize, args: []const Value, st: *const State) Error!Summary {
        const arena = self.mem();
        const caller: State = .{ .heap = st.heap, .top_cell = st.top_cell, .path = .{ .complete = false }, .varying_control = st.varying_control };
        const record_ptr = &self.activations.items[index];
        record_ptr.used = true;
        record_ptr.pending_args = try joinArgs(arena, record_ptr.pending_args, args);
        record_ptr.pending = try joinStates(arena, record_ptr.pending, caller);
        const summary = record_ptr.summary;
        if (!summary.state.reachable) return Summary.bottom;
        return .{ .value = summary.value, .state = try joinStates(arena, caller, summary.state) };
    }

    /// Analyze the body of `func_node` for a call, once or as a fixpoint when
    /// a call inside it reaches the function again. Pass `k` runs the body from
    /// `entry`. When a recursive call fed the record, the pass ends by
    /// comparing the pending input with `entry` and the joined summary with the
    /// previous one: if either grew, the body runs again from the pending
    /// input. Convergence is checked before the cap, as for a loop.
    fn runActivation(
        self: *FlowInterp,
        func_node: NodeIndex,
        tag: NodeTag,
        function: ir.Node.FunctionExpr,
        args: []const Value,
        st: *const State,
    ) Error!Summary {
        const arena = self.mem();
        const entry = heapState(st);
        const depth = self.activations.items.len;
        if (depth >= max_activation_depth) {
            const ref = self.functionRef(func_node) orelse unreachable;
            try self.record(ref.node, tag, .budget_limit);
            return error.BudgetExhausted;
        }
        try self.activations.append(arena, .{
            .func = func_node,
            .entry_args = args,
            .entry = entry,
            .pending_args = args,
            .pending = entry,
            .summary = Summary.bottom,
            .used = false,
        });
        defer self.activations.shrinkRetainingCapacity(depth);

        const cap = @max(self.max_recursion_passes, 1);
        var pass: u32 = 0;
        while (true) {
            pass +|= 1;
            self.activations.items[depth].used = false;
            const input = self.activations.items[depth];
            const result = try self.runBody(function, input.entry_args, input.entry);

            // The body can grow the stack, so the record is read again.
            const record_ptr = &self.activations.items[depth];
            if (!record_ptr.used) {
                record_ptr.summary = result;
                return result;
            }
            self.recursion_passes_peak = @max(self.recursion_passes_peak, pass);
            const changed = !argsEql(record_ptr.pending_args, record_ptr.entry_args) or
                !stateEql(record_ptr.pending, record_ptr.entry) or
                !summaryEql(result, record_ptr.summary);
            record_ptr.summary = result;
            if (!changed) return result;
            record_ptr.entry_args = record_ptr.pending_args;
            record_ptr.entry = record_ptr.pending;
            if (pass >= cap) {
                const ref = self.functionRef(func_node) orelse unreachable;
                try self.record(ref.node, tag, .fixpoint_limit);
                return result;
            }
        }
    }

    /// One pass over a callee body: a fresh environment holding the
    /// parameters, the heap and unnamed cells of `entry`, and no loop frames.
    /// The callee's completions are its own: a return, a failed assert, and the
    /// fallthrough are normal completions that return to the caller.
    fn runBody(self: *FlowInterp, function: ir.Node.FunctionExpr, args: []const Value, entry: State) Error!Summary {
        var st: State = .{ .heap = entry.heap, .top_cell = entry.top_cell, .path = entry.path, .varying_control = entry.varying_control };
        const saved_completions = self.completions;
        const saved_loops = self.loop_frames;
        self.completions = .empty;
        self.loop_frames = .empty;
        defer {
            self.completions = saved_completions;
            self.loop_frames = saved_loops;
        }
        try self.bindParams(function, args, &st);
        try self.exec(function.body, &st);
        return self.summarize(st);
    }

    /// The join of the running callee's completions and its fallthrough.
    fn summarize(self: *FlowInterp, fallthrough: State) Error!Summary {
        const arena = self.mem();
        var out = Summary.bottom;
        for (self.completions.items) |completion| {
            out = try joinSummary(arena, out, .{ .value = completion.value, .state = heapOnly(completion.state) });
        }
        if (fallthrough.reachable) {
            out = try joinSummary(arena, out, .{ .value = Value.clean, .state = heapOnly(fallthrough) });
        }
        return out;
    }

    // --- names ---

    /// The atom of a property name. This is the resolution that code generation
    /// uses (`resolveKeyAtom`), so a literal key and a `.name` access meet in
    /// the same cell.
    fn atomOf(self: *FlowInterp, name: []const u8, string_idx: u16) Error!u16 {
        if (object.lookupPredefinedAtom(name)) |atom| return @truncate(@backingInt(atom));
        if (self.atoms) |table| return @truncate(@backingInt(try table.intern(name)));
        return @truncate(object.Atom.FIRST_DYNAMIC + @as(u32, string_idx));
    }

    /// The name of a string-literal key node, or null for any other node.
    fn literalKey(self: *FlowInterp, key_node: NodeIndex) Error!?u16 {
        if ((self.ir_view.getTag(key_node) orelse return null) != .lit_string) return null;
        const string_idx = self.ir_view.getStringIdx(key_node) orelse return null;
        const text = self.ir_view.getString(string_idx) orelse "";
        return try self.atomOf(text, string_idx);
    }

    // --- reads and writes (R14) ---

    fn siteValue(self: *FlowInterp, site: SiteKey, callable: ?NodeIndex) Error!Value {
        const arena = self.mem();
        return .{
            .origins = try arena.dupe(SiteKey, &.{site}),
            .callables = if (callable) |node| try arena.dupe(NodeIndex, &.{self.functionHandle(node)}) else &.{},
        };
    }

    /// Join `cells` into `acc`: the named cell and the summary, or every cell
    /// when `name` is null.
    fn absorb(self: *FlowInterp, acc: ?Value, cells: Cells, name: ?u16) Error!?Value {
        const arena = self.mem();
        var out = acc;
        if (name) |n| {
            if (cells.named.get(n)) |v| out = try joinOpt(arena, out, v);
        } else {
            var it = cells.named.iterator();
            while (it.next()) |held| out = try joinOpt(arena, out, held.value_ptr.*);
        }
        if (cells.summary) |summary| out = try joinOpt(arena, out, summary);
        return out;
    }

    /// The join of every cell a read of `name` through `o` can see, or null
    /// when it sees none. A static read (`name` set) sees the named cell and
    /// the summary of each origin. A dynamic read sees every cell. Both always
    /// see `top_cell`, because the unnamed object a write went to might be `o`,
    /// and both see every site's cells when `o` may point anywhere.
    fn visible(self: *FlowInterp, st: *const State, o: Value, name: ?u16) Error!?Value {
        const canonical = if (name) |n| try self.heapAtom(n) else null;
        var acc: ?Value = null;
        for (o.origins) |site| {
            if (st.heap.get(site)) |cells| acc = try self.absorb(acc, cells, canonical);
        }
        acc = try self.absorb(acc, st.top_cell, canonical);
        if (o.origins_top) {
            // A capture cell is not an object, so no value points at it.
            var it = st.heap.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.kind == .capture) continue;
                acc = try self.absorb(acc, entry.value_ptr.*, null);
            }
        }
        return acc;
    }

    /// An absent cell is a reachable `undefined`, so a read that sees nothing
    /// yields `clean`. The receiver and key flows join the result as data: a
    /// property of a labelled value, and a selection by a labelled key, carry
    /// the label (R1), and a raw receiver or key removes a defense. This is
    /// the stored content only: a method that the runtime finds on a prototype
    /// is not in any cell.
    fn storedRead(self: *FlowInterp, st: *const State, o: Value, key: Key) Error!Value {
        const seen = try self.visible(st, o, if (key == .name) key.name else null);
        var read = seen orelse Value.clean;
        var receiver_flow = o.flow();
        if (o.schema_view) |view| {
            if (schemaValid(st, view.*)) {
                if (read.origins.len > 0 or read.origins_top) {
                    read.schema_view = view;
                } else if (read.flow().exposed()) {
                    read.defenses.schema_checked = true;
                    read.schema_guard = view.guard;
                }
                if (receiver_flow.exposed()) {
                    receiver_flow.defenses.schema_checked = true;
                    receiver_flow.schema_guard = view.guard;
                }
            }
        }
        // Selection is a separate data contributor (R1). A validator of the
        // object never vouches for a later raw computed key.
        read = withFlow(read, receiver_flow);
        if (key == .dynamic) read = withFlow(read, key.dynamic.flow());
        if (read.schema_view != null) {
            read.defenses.schema_checked = false;
            read.schema_guard = null;
        }
        var exact = key == .name and !o.origins_top and o.origins.len > 0;
        const canonical_name = if (key == .name) try self.heapAtom(key.name) else null;
        var selected: ?Value = null;
        if (exact) for (o.origins) |site| {
            const cells = st.heap.get(site) orelse {
                exact = false;
                break;
            };
            const named = cells.named.get(canonical_name.?) orelse {
                exact = false;
                break;
            };
            if (selected) |prior| {
                if (!valueEql(prior, named)) exact = false;
            } else selected = named;
            if (cells.summary) |summary| {
                if (!valueEql(named, summary)) exact = false;
            }
        };
        if (selected) |named| {
            for ([_]?Value{ st.top_cell.summary, if (canonical_name) |name| st.top_cell.named.get(name) else null }) |possible| if (possible) |value| {
                if (!valueEql(named, value)) exact = false;
            };
        }
        if (!exact) {
            read.callee_exact = false;
            read.io_origin = null;
            read.io_view = null;
            read.request_field = null;
            read.witness_complete = false;
        }
        // These are known runtime source slots rather than an arbitrary
        // possibly absent property. Their replay request supplies the value.
        if (!o.origins_top and o.origins.len > 0 and key == .name and !st.top_cell.written) {
            var pristine_source = true;
            for (o.origins) |site| {
                const cells = st.heap.get(site) orelse {
                    pristine_source = false;
                    break;
                };
                const request_field = site.kind == .request and (key.name == @backingInt(object.Atom.url) or key.name == @backingInt(object.Atom.path) or key.name == @backingInt(object.Atom.method) or key.name == @backingInt(object.Atom.body) or key.name == @backingInt(object.Atom.headers) or key.name == @backingInt(object.Atom.query));
                const authorization = site.kind == .headers and key.name == @backingInt(object.Atom.authorization);
                pristine_source = pristine_source and !cells.written and (request_field or authorization);
            }
            if (pristine_source) read.witness_complete = o.witness_complete;
        }
        if (key == .name) if (exactRequestField(st, o, key.name)) |field| {
            read.request_field = field;
        };
        self.observed_sources = LabelSet.mergeValues(self.observed_sources, read.labels);
        return read;
    }

    fn exactRequestField(st: *const State, receiver: Value, name: u16) ?flow_evidence.RequestField {
        if (receiver.origins_top or receiver.origins.len == 0) return null;
        const field: flow_evidence.RequestField = if (name == @backingInt(object.Atom.method)) .method else if (name == @backingInt(object.Atom.url)) .url else if (name == @backingInt(object.Atom.path)) .path else return null;
        const mask: u3 = @as(u3, 1) << @intCast(@backingInt(field));
        if (st.top_cell.request_fields & mask == 0) return null;
        for (receiver.origins) |site| {
            if (site.kind != .request) return null;
            const cells = st.heap.get(site) orelse return null;
            if (cells.request_fields & mask == 0) return null;
        }
        return field;
    }

    fn schemaValid(st: *const State, view: SchemaView) bool {
        if (st.top_cell.generation == watched_top or st.top_cell.generation != view.top_generation) return false;
        for (view.sites) |version| {
            const cells = st.heap.get(version.site) orelse return false;
            if (cells.generation == watched_top or cells.generation != version.generation) return false;
        }
        return true;
    }

    fn watchSchema(self: *FlowInterp, st: *State, root: Value, guard: ?*const flow_evidence.Guard) Error!?*const SchemaView {
        var queue: std.ArrayList(Value) = .empty;
        var seen: std.AutoHashMapUnmanaged(SiteKey, void) = .empty;
        var versions: std.ArrayList(SiteVersion) = .empty;
        try queue.append(self.mem(), root);
        var top_values = st.top_cell.named.iterator();
        while (top_values.next()) |held| try queue.append(self.mem(), held.value_ptr.*);
        if (st.top_cell.summary) |value| try queue.append(self.mem(), value);
        var next: usize = 0;
        while (next < queue.items.len) : (next += 1) {
            const value = queue.items[next];
            if (value.origins_top) return null;
            for (value.origins) |site| {
                if (seen.contains(site)) continue;
                try seen.put(self.mem(), site, {});
                var cells = st.heap.get(site) orelse Cells{};
                if (cells.generation == watched_top) return null;
                cells.watched = true;
                try st.heap.put(self.mem(), site, cells);
                try versions.append(self.mem(), .{ .site = site, .generation = cells.generation });
                var fields = cells.named.iterator();
                while (fields.next()) |held| try queue.append(self.mem(), held.value_ptr.*);
                if (cells.summary) |summary| try queue.append(self.mem(), summary);
            }
        }
        if (st.top_cell.generation == watched_top) return null;
        st.top_cell.watched = true;
        return try self.hold(SchemaView, .{ .sites = try canonicalSlice(SiteVersion, self.mem(), versions.items, SiteVersion.order), .top_generation = st.top_cell.generation, .guard = guard });
    }

    /// Only prototype methods are callable candidates on the synthetic request
    /// objects. A field such as `headers` or `accept` is data, not an arbitrary
    /// native function. Only the explicit prototype roster supplies method rules.
    fn requestNative(o: Value, text: []const u8) bool {
        for (o.origins) |site| {
            if ((site.kind == .request or site.kind == .response) and findRow(&runtime_prototype_rows, "Request.prototype", text) != null) return true;
            if ((site.kind == .headers or site.kind == .response_headers) and findRow(&runtime_prototype_rows, "Headers.prototype", text) != null) return true;
        }
        return false;
    }

    /// The first argument of a runtime prototype method is a property name.
    /// A literal keeps field precision; any other expression may select every
    /// field and carries its own flow as a computed key.
    fn prototypeKey(self: *FlowInterp, node: NodeIndex, value: Value) Error!Key {
        const call = self.ir_view.getCall(node) orelse return .{ .dynamic = value };
        if (call.args_count > 0) {
            const key_node = self.ir_view.getListIndex(call.args_start, 0);
            if (try self.literalKey(key_node)) |atom| return .{ .name = atom };
        }
        return .{ .dynamic = value };
    }

    /// Headers.get/has/delete compare names without regard to ASCII case,
    /// including properties assigned directly under a mixed-case name.
    fn readHeader(self: *FlowInterp, st: *const State, receiver: Value, key: Key) Error!Value {
        var read = try self.storedRead(st, receiver, key);
        if (key == .name) {
            const name = self.nameOfAtom(key.name) orelse return read;
            for (receiver.origins) |site| {
                if (st.heap.get(site)) |cells| {
                    var it = cells.named.iterator();
                    while (it.next()) |entry| {
                        const property_name = self.heapName(entry.key_ptr.*) orelse continue;
                        if (std.ascii.eqlIgnoreCase(name, property_name)) read = try unionValue(self.mem(), read, entry.value_ptr.*);
                    }
                }
            }
            var top_it = st.top_cell.named.iterator();
            while (top_it.next()) |entry| {
                const property_name = self.heapName(entry.key_ptr.*) orelse continue;
                if (std.ascii.eqlIgnoreCase(name, property_name)) read = try unionValue(self.mem(), read, entry.value_ptr.*);
            }
        }
        return withFlow(read, receiver.flow());
    }

    /// A header setter updates an existing case-insensitive name or creates
    /// a lower-case name. Weak writes keep both possibilities at this site.
    fn writeHeader(self: *FlowInterp, st: *State, receiver: Value, key: Key, value: Value) Error!void {
        if (key == .name) {
            if (self.nameOfAtom(key.name)) |name| {
                const lower = try std.ascii.allocLowerString(self.mem(), name);
                const canonical = try self.atomOf(lower, 0);
                // Reads through top see every site, so conservatively write a
                // dynamic name there rather than choosing one alias.
                if (receiver.origins_top) {
                    try self.writeValue(st, receiver, .{ .dynamic = Value.clean }, value);
                    return;
                }
                for (receiver.origins) |site| {
                    if (st.heap.get(site)) |cells| {
                        var it = cells.named.iterator();
                        while (it.next()) |held| {
                            const atom = held.key_ptr.*;
                            const property_name = self.heapName(atom) orelse continue;
                            if (std.ascii.eqlIgnoreCase(name, property_name)) {
                                const target: Value = .{ .origins = try self.mem().dupe(SiteKey, &.{site}) };
                                try self.writeValue(st, withFlow(target, receiver.flow()), .{ .name = try self.localHeapAtom(atom) }, value);
                            }
                        }
                    }
                }
                try self.writeValue(st, receiver, .{ .name = canonical }, value);
                return;
            }
        }
        try self.writeValue(st, receiver, key, value);
    }

    /// The stored content of a read, with the native function that the runtime
    /// may find under the key (`implicitNative`).
    fn readValue(self: *FlowInterp, st: *const State, o: Value, key: Key) Error!Value {
        if (key == .name and key.name == @backingInt(object.Atom.length) and !o.origins_top and o.origins.len > 0) {
            var arrays = true;
            for (o.origins) |site| arrays = arrays and (site.kind == .allocated_array or (site.kind == .literal and self.sourceView(site.context).getTag(site.node) == .array_literal));
            if (arrays) {
                // Length is a scalar structure read, not an index-insensitive
                // choice of an element or its callable/object provenance.
                return Value.flowing(try self.deepFlow(st, &.{o}));
            }
        }
        const stored = try self.storedRead(st, o, key);
        const native = (try self.implicitNative(o, key)) orelse return stored;
        return withNative(self.mem(), stored, native);
    }

    /// Every cell a scan of `o` can see, with `o`'s labels on the result. This
    /// is what a spread copies and what the tests inspect. A scan reads
    /// elements and does not go through the computed-read rule, but it also
    /// sees the properties of a native site.
    pub fn readAll(self: *FlowInterp, state: State, o: Value) Error!Value {
        const stored = try self.storedRead(&state, o, .index);
        return self.scanNative(stored, o);
    }

    /// The cells a spread of `o` copies, as one cell set.
    fn snapshotCells(self: *FlowInterp, st: *const State, o: Value) Error!Cells {
        const arena = self.mem();
        var out: Cells = .{};
        for (o.origins) |site| {
            if (st.heap.get(site)) |cells| out = try joinCells(arena, out, cells);
        }
        out = try joinCells(arena, out, st.top_cell);
        if (o.origins_top) {
            var it = st.heap.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.kind == .capture) continue;
                out = try joinCells(arena, out, entry.value_ptr.*);
            }
        }
        if (hasNativeSite(o)) {
            out = try joinCells(arena, out, .{ .summary = try self.anyNative() });
        }
        return out;
    }

    fn weakWriteSite(self: *FlowInterp, st: *State, site: SiteKey, name: ?u16, v: Value) Error!void {
        const arena = self.mem();
        const current = st.heap.get(site) orelse Cells{};
        try st.heap.put(arena, site, try weakWriteCells(arena, current, if (name) |n| try self.heapAtom(n) else null, v));
    }

    fn noteResponseFormatWrite(self: *FlowInterp, st: *State, receiver: Value, key: Key) Error!void {
        for (receiver.origins) |site| {
            var parent = site;
            const may_change = switch (site.kind) {
                .response => switch (key) {
                    .name => |name| name == @backingInt(object.Atom.headers),
                    .index, .dynamic => true,
                },
                .response_headers => blk: {
                    parent.kind = .response;
                    break :blk switch (key) {
                        .name => |name| if (self.nameOfAtom(name)) |text| std.ascii.eqlIgnoreCase(text, "content-type") else true,
                        .index, .dynamic => true,
                    };
                },
                .literal, .function, .request, .headers, .query, .router_result, .router_params, .capture, .module_binding, .allocated_array, .allocated_any, .native, .builtin => false,
            };
            if (may_change) {
                var cells = st.heap.get(parent) orelse Cells{};
                cells.html_possible = true;
                try st.heap.put(self.mem(), parent, cells);
            }
        }
    }

    /// A write of `v` to `o.name` or `o[k]`. The stored value carries the
    /// flow of the receiver and the key, because a target chosen by a
    /// labelled value is itself a flow, and a raw receiver or key removes a
    /// defense from every later read of the cell. Every origin takes a weak
    /// update, and a write through an unnamed target lands in `top_cell`. The
    /// expression value of the assignment is `v`, not the stored value.
    fn writeValue(self: *FlowInterp, st: *State, o: Value, key: Key, v: Value) Error!void {
        try self.noteResponseFormatWrite(st, o, key);
        var flow = combineFlows(v.flow(), o.flow());
        var name: ?u16 = null;
        switch (key) {
            .name => |n| name = n,
            .index => {},
            .dynamic => |k| flow = combineFlows(flow, k.flow()),
        }
        // The combined flow already holds `v`, so it replaces the flow of `v`
        // and is not merged with it a second time.
        var stored = v;
        stored.labels = flow.labels;
        stored.defenses = flow.defenses;
        stored.schema_guard = flow.schema_guard;
        stored.html_guard = flow.html_guard;
        stored.witness_complete = flow.witness_complete;
        // The receiver and the key join the stored flow, so a labelled one
        // makes the cell a combination and no longer the source itself.
        if (o.labels.hasAny(declassifiable) or (key == .dynamic and key.dynamic.labels.hasAny(declassifiable))) stored.source_exact = false;
        for (o.origins) |site| try self.weakWriteSite(st, site, name, stored);
        if (o.origins_top) st.top_cell = try weakWriteCells(self.mem(), st.top_cell, if (name) |n| try self.heapAtom(n) else null, stored);
    }

    /// Copy the cells `src` shows to a dynamic read into `site`. Each copied
    /// value takes the source's flow as data. A source that carries labels but
    /// shows no cell (a labelled string) still taints the result, in the
    /// summary, because every element or field of it is derived from it.
    fn spreadInto(self: *FlowInterp, st: *State, site: SiteKey, src: Value, keep_names: bool) Error!void {
        const view = try self.snapshotCells(st, src);
        var it = view.named.iterator();
        while (it.next()) |entry| {
            const name: ?u16 = if (keep_names) try self.localHeapAtom(entry.key_ptr.*) else null;
            try self.weakWriteSite(st, site, name, withFlow(entry.value_ptr.*, src.flow()));
        }
        if (view.summary) |summary| {
            try self.weakWriteSite(st, site, null, withFlow(summary, src.flow()));
        }
        if (!src.labels.isEmpty()) {
            try self.weakWriteSite(st, site, null, Value.flowing(src.flow()));
        }
    }

    // --- expressions ---

    const EvalFrame = union(enum) {
        unary: ir.UnaryOp,
        binary_left: ir.Node.BinaryExpr,
        binary_right: Value,
        short_left: struct { node: NodeIndex, binary: ir.Node.BinaryExpr, state: *State },
        short_right: struct { left: Value, state: *State, right: *State, entry_path: PathEvidence },
        ternary_condition: struct { node: NodeIndex, ternary: ir.Node.TernaryExpr, state: *State },
        ternary_then: struct { ternary: ir.Node.TernaryExpr, state: *State, then_state: *State },
        ternary_else: struct { then_value: Value, state: *State, then_state: *State },
        access_object: struct { node: NodeIndex, tag: NodeTag, member: ir.Node.MemberExpr, state: *State },
        access_key: struct { object: Value, key_node: NodeIndex, state: *State },
        array_item: *PendingArray,
        object_item: *PendingObject,
        call_callee: *PendingCall,
        call_receiver: *PendingCall,
        call_key: *PendingCall,
        call_arg: *PendingCall,
        match_discriminant: *PendingMatch,
        match_arm: *PendingMatch,
    };

    const PendingArray = struct { node: NodeIndex, site: SiteKey, start: u32, count: u16, index: u16 = 0, spread: bool = false };
    const PendingObject = struct { node: NodeIndex, site: SiteKey, start: u32, count: u16, index: u16 = 0, property: NodeIndex = null_node, spread: bool = false };
    const PendingMatch = struct {
        node: NodeIndex,
        expression: ir.Node.MatchExpr,
        state: *State,
        discriminant: Value = Value.clean,
        result: ?Value = null,
        joined: State = .bottom,
        index: u8 = 0,
        has_default: bool = false,
        arm_state: *State = undefined,
    };
    const CallMode = union(enum) {
        ordinary,
        global: struct { row: OperationRow, atom: u16 },
        export_call: ModuleExport,
        property: struct { tag: NodeTag, member: ir.Node.MemberExpr },
        math,
    };
    const PendingCall = struct {
        node: NodeIndex,
        call: ir.Node.CallExpr,
        mode: CallMode,
        state: *State,
        callee: Value = Value.clean,
        receiver: Value = Value.clean,
        key: Key = .index,
        args: std.ArrayList(Value) = .empty,
        index: u16 = 0,
        has_spread: bool = false,
        skipped: ?State = null,
        previous_call_node: NodeIndex,
        previous_callsite: ?NodeIndex,
    };

    pub fn eval(self: *FlowInterp, node: NodeIndex, st: *State) Error!Value {
        const root_tag = self.ir_view.getTag(node) orelse return self.missing(node);
        try self.enter(node, root_tag);
        defer self.native_depth -= 1;
        const saved_call_node = self.current_call_node;
        const saved_callsite = self.root_callsite;
        defer {
            self.current_call_node = saved_call_node;
            self.root_callsite = saved_callsite;
        }
        const frames = &self.eval_frames;
        const base = frames.items.len;
        defer frames.shrinkRetainingCapacity(base);
        var current = node;
        var state = st;
        var result: ?Value = null;
        while (true) {
            if (result == null) {
                const tag = self.ir_view.getTag(current) orelse return self.missing(current);
                self.noteVisited(tag);
                try self.tick(current, tag);
                if (frames.items.len - base >= self.max_steps) {
                    try self.record(current, tag, .budget_limit);
                    return error.BudgetExhausted;
                }
                switch (tag) {
                    .lit_string => {
                        const text = self.ir_view.getString(self.ir_view.getStringIdx(current) orelse return self.missing(current)) orelse return self.missing(current);
                        result = .{ .html_type = containsIgnoreCase(text, "text/html") or containsIgnoreCase(text, "application/xhtml+xml") };
                    },
                    .lit_int, .lit_float, .lit_bool, .lit_null, .lit_undefined => result = Value.clean,
                    .identifier => result = try self.evalIdentifier(current, state),
                    .binary_op => {
                        const binary = self.ir_view.getBinary(current) orelse return self.missing(current);
                        switch (binary.op) {
                            .and_op, .or_op, .nullish => try frames.append(self.mem(), .{ .short_left = .{ .node = current, .binary = binary, .state = state } }),
                            else => try frames.append(self.mem(), .{ .binary_left = binary }),
                        }
                        current = binary.left;
                    },
                    .unary_op => {
                        const unary = self.ir_view.getUnary(current) orelse return self.missing(current);
                        try frames.append(self.mem(), .{ .unary = unary.op });
                        current = unary.operand;
                    },
                    .ternary => {
                        state.path.complete = false;
                        const ternary = self.ir_view.getTernary(current) orelse return self.missing(current);
                        try frames.append(self.mem(), .{ .ternary_condition = .{ .node = current, .ternary = ternary, .state = state } });
                        current = ternary.condition;
                    },
                    .member_access, .optional_chain, .computed_access => {
                        if (tag == .optional_chain) state.path.complete = false;
                        const member = self.ir_view.getMember(current) orelse return self.missing(current);
                        try frames.append(self.mem(), .{ .access_object = .{ .node = current, .tag = tag, .member = member, .state = state } });
                        current = member.object;
                    },
                    .assignment => result = try self.evalAssignment(current, state),
                    .array_literal => {
                        const array = self.ir_view.getArray(current) orelse return self.missing(current);
                        const pending = try self.mem().create(PendingArray);
                        pending.* = .{ .node = current, .site = .{ .kind = .literal, .node = current, .context = self.active_module, .call = self.allocation_context, .phase = self.phase }, .start = array.elements_start, .count = array.elements_count };
                        if (!try self.scheduleArrayItem(pending, frames, &current)) result = try self.siteValue(pending.site, null);
                    },
                    .object_literal => {
                        const object_expr = self.ir_view.getObject(current) orelse return self.missing(current);
                        const pending = try self.mem().create(PendingObject);
                        pending.* = .{ .node = current, .site = .{ .kind = .literal, .node = current, .context = self.active_module, .call = self.allocation_context, .phase = self.phase }, .start = object_expr.properties_start, .count = object_expr.properties_count };
                        if (!try self.scheduleObjectItem(pending, frames, &current)) result = try self.siteValue(pending.site, null);
                    },
                    .function_expr, .arrow_function => {
                        const site: SiteKey = .{ .kind = .function, .node = current, .context = self.active_module, .call = self.allocation_context, .phase = self.phase };
                        result = try self.siteValue(site, current);
                    },
                    .call => try self.scheduleCall(current, state, frames, &current, &result),
                    .match_expr => {
                        state.path.complete = false;
                        const expression = self.ir_view.getMatchExpr(current) orelse return self.missing(current);
                        const pending = try self.mem().create(PendingMatch);
                        pending.* = .{ .node = current, .expression = expression, .state = state };
                        try frames.append(self.mem(), .{ .match_discriminant = pending });
                        current = expression.discriminant;
                    },
                    else => result = try self.unresolvedNode(current, tag), // exhaustive: non-expression tags are refused here.
                }
                continue;
            }

            const value = result.?;
            if (frames.items.len == base) return value;
            const frame = frames.pop().?;
            result = null;
            switch (frame) {
                .unary => |op| result = switch (op) {
                    .transparent => value,
                    else => Value.flowing(value.flow()),
                },
                .binary_left => |binary| {
                    try frames.append(self.mem(), .{ .binary_right = value });
                    current = binary.right;
                },
                .binary_right => |left| result = Value.flowing(combineFlows(left.flow(), value.flow())),
                .short_left => |pending| {
                    self.markControl(pending.state, pending.node, value);
                    const right_state = try self.mem().create(State);
                    right_state.* = pending.state.*;
                    const entry_path = pending.state.path;
                    if (pending.binary.op == .nullish) right_state.path.complete = false else try self.branchEvidence(right_state, pending.binary.left, pending.binary.op == .or_op);
                    try frames.append(self.mem(), .{ .short_right = .{ .left = value, .state = pending.state, .right = right_state, .entry_path = entry_path } });
                    state = right_state;
                    current = pending.binary.right;
                },
                .short_right => |pending| {
                    const unchanged = stateEql(pending.state.*, pending.right.*) and pending.entry_path.io_calls.len == pending.right.path.io_calls.len and
                        (pending.entry_path.io_calls.len == 0 or pending.entry_path.io_calls.ptr == pending.right.path.io_calls.ptr);
                    pending.state.* = try joinStates(self.mem(), pending.state.*, pending.right.*);
                    if (unchanged) pending.state.path = pending.entry_path;
                    state = pending.state;
                    var selected = try joinValue(self.mem(), pending.left, value);
                    selected.witness_complete = false;
                    result = selected;
                },
                .ternary_condition => |pending| {
                    self.markControl(pending.state, pending.node, value);
                    const then_state = try self.mem().create(State);
                    then_state.* = pending.state.*;
                    try frames.append(self.mem(), .{ .ternary_then = .{ .ternary = pending.ternary, .state = pending.state, .then_state = then_state } });
                    state = then_state;
                    current = pending.ternary.then_branch;
                },
                .ternary_then => |pending| {
                    try frames.append(self.mem(), .{ .ternary_else = .{ .then_value = value, .state = pending.state, .then_state = pending.then_state } });
                    state = pending.state;
                    current = pending.ternary.else_branch;
                },
                .ternary_else => |pending| {
                    pending.state.* = try joinStates(self.mem(), pending.then_state.*, pending.state.*);
                    state = pending.state;
                    result = try joinValue(self.mem(), pending.then_value, value);
                },
                .access_object => |pending| switch (pending.tag) {
                    .member_access => result = try self.readValue(pending.state, value, .{ .name = pending.member.property }),
                    .optional_chain => {
                        self.markControl(pending.state, pending.node, value);
                        result = try joinValue(self.mem(), try self.readValue(pending.state, value, .{ .name = pending.member.property }), Value.clean);
                    },
                    .computed_access => {
                        try frames.append(self.mem(), .{ .access_key = .{ .object = value, .key_node = pending.member.computed, .state = pending.state } });
                        state = pending.state;
                        current = pending.member.computed;
                    },
                    // exhaustive: only the three access tags create this frame.
                    else => unreachable,
                },
                .access_key => |pending| {
                    state = pending.state;
                    result = try self.readValue(state, pending.object, try self.keyFromValue(pending.key_node, value));
                },
                .array_item => |pending| {
                    if (pending.spread) try self.spreadInto(state, pending.site, value, false) else try self.weakWriteSite(state, pending.site, null, value);
                    pending.index += 1;
                    if (!try self.scheduleArrayItem(pending, frames, &current)) result = try self.siteValue(pending.site, null);
                },
                .object_item => |pending| {
                    if (pending.spread) {
                        try self.spreadInto(state, pending.site, value, true);
                    } else {
                        const property = self.ir_view.getProperty(pending.property) orelse return self.missing(pending.node);
                        if (try self.literalKey(property.key)) |name| {
                            try self.weakWriteSite(state, pending.site, name, value);
                        } else {
                            try self.record(pending.property, .object_property, .refused_by_parser);
                            try self.weakWriteSite(state, pending.site, null, value);
                        }
                    }
                    pending.index += 1;
                    if (!try self.scheduleObjectItem(pending, frames, &current)) result = try self.siteValue(pending.site, null);
                },
                .call_callee => |pending| {
                    pending.callee = value;
                    if (!value.callee_exact) pending.state.path = .{ .complete = false };
                    if (value.native_export) |resolved| pending.mode = .{ .export_call = resolved.* };
                    try self.scheduleCallArg(pending, frames, &current, &result);
                },
                .call_receiver => |pending| {
                    pending.receiver = value;
                    const property = pending.mode.property;
                    if (property.tag == .computed_access) {
                        try frames.append(self.mem(), .{ .call_key = pending });
                        current = property.member.computed;
                    } else {
                        pending.key = .{ .name = property.member.property };
                        if (property.tag == .optional_chain) {
                            self.markControl(pending.state, pending.node, value);
                            pending.skipped = pending.state.*;
                            pending.state.path.complete = false;
                        }
                        try self.scheduleCallArg(pending, frames, &current, &result);
                    }
                },
                .call_key => |pending| {
                    pending.key = try self.keyFromValue(pending.mode.property.member.computed, value);
                    try self.scheduleCallArg(pending, frames, &current, &result);
                },
                .call_arg => |pending| {
                    try pending.args.append(self.mem(), value);
                    pending.index += 1;
                    try self.scheduleCallArg(pending, frames, &current, &result);
                },
                .match_discriminant => |pending| {
                    pending.discriminant = value;
                    if (varyingFlow(value.flow()) or try self.patternsVary(pending.expression, value, pending.state)) self.markSite(pending.state, pending.node);
                    if (try self.scheduleMatchArm(pending, frames, &current, &result)) {
                        state = pending.arm_state;
                    } else {
                        state = pending.state;
                    }
                },
                .match_arm => |pending| {
                    pending.result = try joinOpt(self.mem(), pending.result, value);
                    pending.joined = try joinStates(self.mem(), pending.joined, pending.arm_state.*);
                    pending.index += 1;
                    if (try self.scheduleMatchArm(pending, frames, &current, &result)) {
                        state = pending.arm_state;
                    } else {
                        state = pending.state;
                    }
                },
            }
        }
    }

    fn scheduleArrayItem(self: *FlowInterp, pending: *PendingArray, frames: *std.ArrayList(EvalFrame), current: *NodeIndex) Error!bool {
        if (pending.index >= pending.count) return false;
        const element = self.ir_view.getListIndex(pending.start, pending.index);
        pending.spread = (self.ir_view.getTag(element) orelse unknown_tag) == .spread;
        current.* = if (pending.spread) blk: {
            self.noteVisited(.spread);
            break :blk self.ir_view.getOptValue(element) orelse {
                _ = try self.missing(pending.node);
                return false;
            };
        } else element;
        try frames.append(self.mem(), .{ .array_item = pending });
        return true;
    }

    fn scheduleObjectItem(self: *FlowInterp, pending: *PendingObject, frames: *std.ArrayList(EvalFrame), current: *NodeIndex) Error!bool {
        while (pending.index < pending.count) {
            const property = self.ir_view.getListIndex(pending.start, pending.index);
            const tag = self.ir_view.getTag(property) orelse unknown_tag;
            switch (tag) {
                .object_property => {
                    self.noteVisited(.object_property);
                    pending.property = property;
                    pending.spread = false;
                    const data = self.ir_view.getProperty(property) orelse {
                        _ = try self.missing(pending.node);
                        return false;
                    };
                    current.* = data.value;
                    try frames.append(self.mem(), .{ .object_item = pending });
                    return true;
                },
                .object_spread => {
                    self.noteVisited(.object_spread);
                    pending.property = property;
                    pending.spread = true;
                    current.* = self.ir_view.getOptValue(property) orelse {
                        _ = try self.missing(pending.node);
                        return false;
                    };
                    try frames.append(self.mem(), .{ .object_item = pending });
                    return true;
                },
                else => {
                    _ = try self.unresolvedNode(property, tag); // exhaustive: parser-refused object members have no value to evaluate.
                    pending.index += 1;
                },
            }
        }
        return false;
    }

    fn scheduleCall(self: *FlowInterp, node: NodeIndex, state: *State, frames: *std.ArrayList(EvalFrame), current: *NodeIndex, result: *?Value) Error!void {
        const call = self.ir_view.getCall(node) orelse {
            result.* = try self.missing(node);
            return;
        };
        const callee_tag = self.ir_view.getTag(call.callee) orelse unknown_tag;
        const pending = try self.mem().create(PendingCall);
        pending.* = .{ .node = node, .call = call, .mode = .ordinary, .state = state, .previous_call_node = self.current_call_node, .previous_callsite = self.root_callsite };
        self.current_call_node = self.functionHandle(node);
        if (self.active_module == 0 and self.activations.items.len == 0) self.root_callsite = node;

        if (callee_tag == .member_access or callee_tag == .optional_chain or callee_tag == .computed_access) {
            const member = self.ir_view.getMember(call.callee) orelse {
                result.* = try self.finishPendingCall(pending);
                return;
            };
            self.noteVisited(callee_tag);
            pending.mode = if (self.isMathOpcode(callee_tag, member, call.args_count)) .math else .{ .property = .{ .tag = callee_tag, .member = member } };
            if (pending.mode == .math) return self.scheduleCallArg(pending, frames, current, result);
            try frames.append(self.mem(), .{ .call_receiver = pending });
            current.* = member.object;
            return;
        }

        const binding = if (callee_tag == .identifier) self.ir_view.getBinding(call.callee) else null;
        const overwritten = if (binding) |b| self.persistent_globals and (try self.loadGlobal(state, b.name_atom)) != null else false;
        if (!overwritten) if (try self.exportCallee(call.callee)) |resolved| {
            pending.mode = .{ .export_call = resolved };
            return self.scheduleCallArg(pending, frames, current, result);
        };
        if (if (overwritten) null else try self.globalFunction(call.callee)) |global| {
            pending.mode = .{ .global = .{ .row = global.row, .atom = global.atom } };
            return self.scheduleCallArg(pending, frames, current, result);
        }
        try frames.append(self.mem(), .{ .call_callee = pending });
        current.* = call.callee;
    }

    fn scheduleCallArg(self: *FlowInterp, pending: *PendingCall, frames: *std.ArrayList(EvalFrame), current: *NodeIndex, result: *?Value) Error!void {
        while (pending.index < pending.call.args_count) {
            const argument = self.ir_view.getListIndex(pending.call.args_start, pending.index);
            if ((self.ir_view.getTag(argument) orelse unknown_tag) == .spread) {
                self.noteVisited(.spread);
                try self.record(argument, .spread, .refused_by_strict);
                pending.has_spread = true;
                pending.index += 1;
                continue;
            }
            try frames.append(self.mem(), .{ .call_arg = pending });
            current.* = argument;
            return;
        }
        result.* = try self.finishPendingCall(pending);
    }

    fn finishPendingCall(self: *FlowInterp, pending: *PendingCall) Error!Value {
        defer {
            self.current_call_node = pending.previous_call_node;
            self.root_callsite = pending.previous_callsite;
        }
        var value = if (pending.has_spread) Value.top else switch (pending.mode) {
            .ordinary => try self.applyOrdinaryCall(pending.node, pending.callee, pending.args.items, pending.state),
            .global => |global| try self.applyRule(pending.state, pending.node, global.row, try self.nativeFunction(global.atom), pending.args.items),
            .export_call => |resolved| try self.applyExportCall(pending.node, pending.call, resolved, pending.args.items, pending.state),
            .math => Value.flowing(try self.deepFlow(pending.state, pending.args.items)),
            .property => try self.dispatchPropertyCallValues(pending.node, pending.receiver, pending.key, pending.args.items, pending.state),
        };
        if (pending.skipped) |skipped| {
            pending.state.* = try joinStates(self.mem(), skipped, pending.state.*);
            value = try joinValue(self.mem(), value, Value.clean);
        }
        return value;
    }

    fn scheduleMatchArm(self: *FlowInterp, pending: *PendingMatch, frames: *std.ArrayList(EvalFrame), current: *NodeIndex, result: *?Value) Error!bool {
        while (pending.index < pending.expression.arms_count) {
            const arm_node = self.ir_view.getListIndex(pending.expression.arms_start, pending.index);
            const arm = self.ir_view.getMatchArm(arm_node) orelse {
                result.* = try self.missing(pending.node);
                return false;
            };
            self.noteVisited(.match_arm);
            if (arm.pattern == null_node) pending.has_default = true;
            pending.arm_state = try self.mem().create(State);
            pending.arm_state.* = pending.state.*;
            if (arm.kind == .callback) {
                const previous_call = self.current_call_node;
                self.current_call_node = self.functionHandle(pending.node);
                defer self.current_call_node = previous_call;
                const summary = try self.invoke(self.functionHandle(arm.body), &.{pending.discriminant}, pending.arm_state);
                const value = try self.takeSummary(pending.node, pending.arm_state, summary, .{});
                if (pending.arm_state.reachable) pending.result = try joinOpt(self.mem(), pending.result, value);
                pending.joined = try joinStates(self.mem(), pending.joined, pending.arm_state.*);
                pending.index += 1;
                continue;
            }
            try self.bindPattern(arm.pattern, pending.discriminant, pending.arm_state);
            try frames.append(self.mem(), .{ .match_arm = pending });
            current.* = arm.body;
            return true;
        }
        if (!pending.has_default) {
            pending.result = try joinOpt(self.mem(), pending.result, Value.clean);
            pending.joined = try joinStates(self.mem(), pending.joined, pending.state.*);
        }
        pending.state.* = pending.joined;
        result.* = pending.result orelse Value.clean;
        return false;
    }

    fn evalIdentifier(self: *FlowInterp, node: NodeIndex, st: *State) Error!Value {
        const binding = self.ir_view.getBinding(node) orelse return self.missing(node);
        switch (binding.kind) {
            .local, .argument => {
                if (self.loadLocal(st, packBindingKey(binding.scope_id, binding.slot))) |v| return v;
                // Read before its declaration ran. The runtime does not hoist
                // a function declaration, so the slot holds something this
                // evaluator never saw.
                try self.record(node, .identifier, .read_before_declaration);
                return Value.top;
            },
            // A closure reads the cell of the binding the parser's scope
            // analysis names. Without a table there is no cell to read.
            .upvalue => {
                const key = self.upvalueKey(binding) orelse {
                    try self.record(node, .identifier, .capture_unplaced);
                    return Value.top;
                };
                return self.captureValue(st, key);
            },
            // A module function is a fixed value; any other module name is
            // state the evaluator does not place. An undeclared global that the module level
            // never binds is a builtin.
            .global, .undeclared_global => {
                if (self.persistent_globals) {
                    if ((try self.loadGlobal(st, binding.name_atom))) |value| return value;
                    if (try self.moduleExport(binding.name_atom)) |resolved| return self.exportValue(resolved);
                    if (try self.moduleBinds(binding.name_atom)) {
                        try self.record(node, .identifier, .read_before_declaration);
                        return Value.top;
                    }
                }
                // An export that is not a callee is its native function value.
                if (binding.kind == .global) {
                    if (try self.moduleExport(binding.name_atom)) |resolved| return self.exportValue(resolved);
                }
                if (try self.moduleFunction(binding.name_atom)) |func_node| {
                    // Module initialization makes every module-level function.
                    const site: SiteKey = .{ .kind = .function, .node = func_node, .context = self.active_module, .call = self.allocation_context, .phase = .initialization };
                    return self.siteValue(site, func_node);
                }
                if (binding.kind == .undeclared_global and !try self.moduleBinds(binding.name_atom)) {
                    return self.builtinGlobal(node, binding.name_atom);
                }
                try self.record(node, .identifier, .module_state_unmodeled);
                return Value.top;
            },
        }
    }

    /// Evaluate a computed key once. A string literal is a static name, and a
    /// numeric literal names an element.
    fn evalKey(self: *FlowInterp, key_node: NodeIndex, st: *State) Error!Key {
        const value = try self.eval(key_node, st);
        return self.keyFromValue(key_node, value);
    }

    fn keyFromValue(self: *FlowInterp, key_node: NodeIndex, value: Value) Error!Key {
        if (try self.literalKey(key_node)) |name| return .{ .name = name };
        const tag = self.ir_view.getTag(key_node) orelse return .{ .dynamic = value };
        if (tag == .lit_int or tag == .lit_float) return .index;
        return .{ .dynamic = value };
    }

    /// The combined value of `old op rhs` for a compound assignment. A logical
    /// operator runs its right side on some paths only.
    fn compoundValue(self: *FlowInterp, node: NodeIndex, op: ir.BinaryOp, old: Value, rhs_node: NodeIndex, st: *State) Error!Value {
        switch (op) {
            .and_op, .or_op, .nullish => {
                self.markControl(st, node, old);
                var right_state = st.*;
                right_state.path.complete = false;
                const rhs = try self.eval(rhs_node, &right_state);
                st.* = try joinStates(self.mem(), st.*, right_state);
                return joinValue(self.mem(), old, rhs);
            },
            else => {
                const rhs = try self.eval(rhs_node, st);
                return Value.flowing(combineFlows(old.flow(), rhs.flow()));
            },
        }
    }

    fn evalAssignment(self: *FlowInterp, node: NodeIndex, st: *State) Error!Value {
        const asg = self.ir_view.getAssignment(node) orelse return self.missing(node);
        const target_tag = self.ir_view.getTag(asg.target) orelse return self.missing(node);
        switch (target_tag) {
            .identifier => {
                const binding = self.ir_view.getBinding(asg.target) orelse return self.missing(node);
                switch (binding.kind) {
                    .local, .argument => {
                        const key = packBindingKey(binding.scope_id, binding.slot);
                        const assigned = if (asg.op) |op| blk: {
                            const old = self.loadLocal(st, key) orelse old_blk: {
                                try self.record(asg.target, .identifier, .read_before_declaration);
                                break :old_blk Value.top;
                            };
                            break :blk try self.compoundValue(node, op, old, asg.value, st);
                        } else try self.eval(asg.value, st);
                        try self.storeLocal(st, key, assigned);
                        return assigned;
                    },
                    // ZTS073 refuses a write to a binding of an enclosing
                    // function, so an accepted program never reaches this arm.
                    // Fail closed if one does.
                    .upvalue => {
                        const assigned = try self.eval(asg.value, st);
                        try self.record(node, .assignment, .capture_unplaced);
                        return assigned;
                    },
                    // Module state has no cell here unless globals persist.
                    .global, .undeclared_global => {
                        const assigned = if (asg.op) |op|
                            try self.compoundValue(node, op, (try self.loadGlobal(st, binding.name_atom)) orelse Value.top, asg.value, st)
                        else
                            try self.eval(asg.value, st);
                        if (self.persistent_globals) {
                            try self.notePersistentGlobalWrite(node);
                            try self.storeGlobal(st, binding.name_atom, assigned);
                        } else try self.record(node, .assignment, .module_state_unmodeled);
                        return assigned;
                    },
                }
            },
            .member_access => {
                // Receiver first, then the right side. The receiver value is
                // kept for the write, so a right side that reassigns the
                // receiver's binding does not move the write.
                const m = self.ir_view.getMember(asg.target) orelse return self.missing(node);
                const o = try self.eval(m.object, st);
                const key: Key = .{ .name = m.property };
                return self.assignThrough(node, st, o, key, asg);
            },
            .computed_access => {
                const m = self.ir_view.getMember(asg.target) orelse return self.missing(node);
                const o = try self.eval(m.object, st);
                const key = try self.evalKey(m.computed, st);
                return self.assignThrough(node, st, o, key, asg);
            },
            // The restricted profile has no other assignment target.
            else => {
                _ = try self.eval(asg.value, st);
                try self.record(node, .assignment, .refused_by_parser);
                return Value.top;
            },
        }
    }

    fn assignThrough(self: *FlowInterp, node: NodeIndex, st: *State, o: Value, key: Key, asg: ir.Node.AssignExpr) Error!Value {
        const assigned = if (asg.op) |op| blk: {
            const old = try self.readValue(st, o, key);
            break :blk try self.compoundValue(node, op, old, asg.value, st);
        } else try self.eval(asg.value, st);
        try self.notePersistentWrite(node, o);
        try self.writeValue(st, o, key, assigned);
        // A shared runtime object is shared by every request.
        if (hasBuiltinSite(o) and !self.persistent_globals) try self.record(node, .assignment, .module_state_unmodeled);
        return assigned;
    }

    /// Bind the names a pattern holds. A binding gets the static read of its
    /// field or element from the discriminant, so it carries that cell and the
    /// discriminant's labels and not a neighbouring field's. A nested record or
    /// array pattern reads the same way and binds below that read.
    fn bindPattern(self: *FlowInterp, pattern: NodeIndex, disc: Value, st: *State) Error!void {
        if (pattern == null_node) return;
        const tag = self.ir_view.getTag(pattern) orelse return;
        switch (tag) {
            .match_pattern => {
                self.noteVisited(.match_pattern);
                const pat = self.ir_view.getMatchPattern(pattern) orelse return;
                var i: u16 = 0;
                while (i < pat.props_count) : (i += 1) {
                    const prop_idx = self.ir_view.getListIndex(pat.props_start, i);
                    const prop = self.ir_view.getProperty(prop_idx) orelse continue;
                    self.noteVisited(.object_property);
                    if (prop.value == null_node) continue;
                    const value_tag = self.ir_view.getTag(prop.value) orelse continue;
                    switch (value_tag) {
                        .identifier => {
                            const binding = self.ir_view.getBinding(prop.value) orelse continue;
                            const name = (try self.literalKey(prop.key)) orelse {
                                try self.record(prop_idx, .object_property, .refused_by_parser);
                                continue;
                            };
                            const field = try self.readValue(st, disc, .{ .name = name });
                            try self.storeLocal(st, packBindingKey(binding.scope_id, binding.slot), field);
                        },
                        .match_pattern, .array_pattern => {
                            const name = (try self.literalKey(prop.key)) orelse {
                                try self.record(prop_idx, .object_property, .refused_by_parser);
                                continue;
                            };
                            const field = try self.readValue(st, disc, .{ .name = name });
                            try self.bindPattern(prop.value, field, st);
                        },
                        // exhaustive: a record pattern field holds a binding, a
                        // nested pattern, or a literal. A literal is a
                        // discriminant test and binds nothing, and the tags the
                        // parser never puts in a pattern bind nothing either.
                        else => {},
                    }
                }
            },
            .array_pattern => {
                self.noteVisited(.array_pattern);
                const arr = self.ir_view.getArray(pattern) orelse return;
                var i: u16 = 0;
                while (i < arr.elements_count) : (i += 1) {
                    const element = self.ir_view.getListIndex(arr.elements_start, i);
                    // A hole reads nothing.
                    if (element == null_node) continue;
                    const element_tag = self.ir_view.getTag(element) orelse continue;
                    // Only a record or array element can hold a binding.
                    if (element_tag != .match_pattern and element_tag != .array_pattern) continue;
                    const elem = try self.readValue(st, disc, .index);
                    try self.bindPattern(element, elem, st);
                }
            },
            .match_type_test => self.noteVisited(.match_type_test),
            // exhaustive: an arm pattern is a record, an array, a type test, a
            // literal, or the default. Only the first two bind a name, and a
            // literal is a discriminant test that binds nothing.
            else => {},
        }
    }

    /// Whether an arm of `expression` tests a part of `disc` that varies between requests: a
    /// field a record pattern names, or an element an array pattern reads. The answer sets
    /// `varying_control` and no data label (D9).
    fn patternsVary(self: *FlowInterp, expression: ir.Node.MatchExpr, disc: Value, st: *const State) Error!bool {
        var i: u16 = 0;
        while (i < expression.arms_count) : (i += 1) {
            const arm = self.ir_view.getMatchArm(self.ir_view.getListIndex(expression.arms_start, i)) orelse continue;
            if (try self.patternVaries(arm.pattern, disc, st)) return true;
        }
        return false;
    }

    /// Whether `pattern` tests a field or element of `disc` that varies, at any nesting depth.
    fn patternVaries(self: *FlowInterp, pattern: NodeIndex, disc: Value, st: *const State) Error!bool {
        if (pattern == null_node) return false;
        const tag = self.ir_view.getTag(pattern) orelse return false;
        self.noteVisited(tag);
        switch (tag) {
            .match_pattern => {
                const pat = self.ir_view.getMatchPattern(pattern) orelse return false;
                var i: u16 = 0;
                while (i < pat.props_count) : (i += 1) {
                    const prop = self.ir_view.getProperty(self.ir_view.getListIndex(pat.props_start, i)) orelse continue;
                    const name = (try self.literalKey(prop.key)) orelse continue;
                    const field = try self.readValue(st, disc, .{ .name = name });
                    // A binding (`t` or `t: v`) reads the field and does not constrain it. A literal,
                    // a type test, a nested pattern, and `_` (a presence test) do constrain it.
                    if (prop.value != null_node and self.ir_view.getTag(prop.value) == .identifier) continue;
                    if (varyingFlow(field.flow())) return true;
                    if (prop.value == null_node) continue;
                    const value_tag = self.ir_view.getTag(prop.value) orelse continue;
                    if ((value_tag == .match_pattern or value_tag == .array_pattern) and try self.patternVaries(prop.value, field, st)) return true;
                }
                return false;
            },
            .array_pattern => {
                const arr = self.ir_view.getArray(pattern) orelse return false;
                if (arr.elements_count == 0) return false;
                const element = try self.readValue(st, disc, .index);
                if (varyingFlow(element.flow())) return true;
                var i: u16 = 0;
                while (i < arr.elements_count) : (i += 1) {
                    const sub = self.ir_view.getListIndex(arr.elements_start, i);
                    if (sub == null_node) continue;
                    const sub_tag = self.ir_view.getTag(sub) orelse continue;
                    if ((sub_tag == .match_pattern or sub_tag == .array_pattern) and try self.patternVaries(sub, element, st)) return true;
                }
                return false;
            },
            // exhaustive: any other pattern tag (a literal, a type test, a binding, a wildcard)
            // tests only the whole value it meets. The caller or the enclosing arm of this
            // function has already read the flow of that value (a field or an element).
            else => return false,
        }
    }

    // --- statements ---

    pub fn exec(self: *FlowInterp, node: NodeIndex, st: *State) Error!void {
        // A statement after `return` never runs.
        if (!st.reachable) return;
        const tag = self.ir_view.getTag(node) orelse {
            _ = try self.missing(node);
            return;
        };
        self.noteVisited(tag);
        try self.tick(node, tag);
        try self.enter(node, tag);
        defer self.native_depth -= 1;
        switch (tag) {
            .block => {
                const b = self.ir_view.getBlock(node) orelse {
                    _ = try self.missing(node);
                    return;
                };
                var i: u16 = 0;
                while (i < b.stmts_count and st.reachable) : (i += 1) {
                    try self.exec(self.ir_view.getListIndex(b.stmts_start, i), st);
                }
            },
            .var_decl => {
                const vd = self.ir_view.getVarDecl(node) orelse {
                    _ = try self.missing(node);
                    return;
                };
                // Code generation stores `undefined` for a declaration without
                // an initializer, so the binding is `clean` and not whatever an
                // earlier block left in the reused slot.
                const v = if (vd.init == null_node) Value.clean else try self.eval(vd.init, st);
                try self.bindDeclared(st, vd.binding, v, node, tag);
            },
            .function_decl => {
                // In statement order, like the runtime: there is no hoisting.
                const vd = self.ir_view.getVarDecl(node) orelse {
                    _ = try self.missing(node);
                    return;
                };
                if (self.ir_view.getFunctionOfDecl(node) == null) {
                    _ = try self.missing(node);
                    return;
                }
                const v = try self.eval(vd.init, st);
                try self.bindDeclared(st, vd.binding, v, node, tag);
            },
            .expr_stmt => {
                if (self.ir_view.getOptValue(node)) |expr| _ = try self.eval(expr, st);
            },
            .if_stmt => {
                const s = self.ir_view.getIfStmt(node) orelse {
                    _ = try self.missing(node);
                    return;
                };
                self.markControl(st, node, try self.eval(s.condition, st));
                var then_state = st.*;
                try self.branchEvidence(&then_state, s.condition, false);
                try self.exec(s.then_branch, &then_state);
                try self.branchEvidence(st, s.condition, true);
                if (s.else_branch != null_node) try self.exec(s.else_branch, st);
                st.* = try joinStates(self.mem(), then_state, st.*);
            },
            .return_stmt => {
                const v = if (self.ir_view.getOptValue(node)) |expr|
                    try self.eval(expr, st)
                else
                    Value.clean;
                // A call in the expression that never returns leaves nothing
                // to return.
                if (!st.reachable) return;
                try self.completions.append(self.mem(), .{ .kind = .returned, .node = self.ir_view.getOptValue(node) orelse node, .value = v, .state = st.* });
                st.* = State.bottom;
            },
            .assert_stmt => {
                const s = self.ir_view.getAssertStmt(node) orelse {
                    _ = try self.missing(node);
                    return;
                };
                self.markControl(st, node, try self.eval(s.condition, st));
                if (!st.reachable) return;
                // The assert held on the path that continues, so the original
                // state goes on. The failure is a completion of its own.
                var failed = st.*;
                try self.branchEvidence(&failed, s.condition, true);
                try self.branchEvidence(st, s.condition, false);
                if (s.error_expr == null_node) {
                    try self.completions.append(self.mem(), .{ .kind = .halt, .node = node, .value = Value.clean, .state = failed });
                } else {
                    const message = try self.eval(s.error_expr, &failed);
                    if (!failed.reachable) return;
                    try self.completions.append(self.mem(), .{ .kind = .assert_message, .node = node, .value = message, .state = failed });
                }
            },

            // An expression used as a statement runs for its effects.
            .lit_int,
            .lit_float,
            .lit_string,
            .lit_bool,
            .lit_null,
            .lit_undefined,
            .identifier,
            .binary_op,
            .unary_op,
            .ternary,
            .call,
            .member_access,
            .computed_access,
            .optional_chain,
            .assignment,
            .array_literal,
            .object_literal,
            .object_property,
            .object_spread,
            .function_expr,
            .arrow_function,
            .spread,
            .match_expr,
            .match_arm,
            .match_pattern,
            .match_type_test,
            => _ = try self.eval(node, st),

            .for_of_stmt => try self.execForOf(node, st),
            .break_stmt, .continue_stmt => try self.leaveLoop(node, tag, st),

            // The forms the parser refuses, and the structural tags that a
            // parent reads through its accessor.
            .array_pattern,
            .pattern_element,
            .import_decl,
            .import_specifier,
            .export_decl,
            .program,
            => try self.record(node, tag, ownerOf(tag)),
        }
    }

    /// `break` or `continue`: park the current state in the
    /// innermost loop frame and make the current state bottom. With no frame
    /// the parser would have refused the statement, so a synthetic node is
    /// unresolved.
    fn leaveLoop(self: *FlowInterp, node: NodeIndex, tag: NodeTag, st: *State) Error!void {
        if (self.loop_frames.items.len == 0) {
            try self.record(node, tag, .refused_by_parser);
            st.* = State.bottom;
            return;
        }
        const arena = self.mem();
        const frame = &self.loop_frames.items[self.loop_frames.items.len - 1];
        switch (tag) {
            .break_stmt => try frame.breaks.append(arena, st.*),
            .continue_stmt => try frame.continues.append(arena, st.*),
            else => try self.record(node, tag, .not_produced),
        }
        st.* = State.bottom;
    }

    /// A `for...of` loop as a fixpoint over the loop head.
    ///
    /// The iterable is evaluated once, as code generation does. Pass `k` binds
    /// the loop variable to every cell the iterable shows in `head_k` (an
    /// earlier iteration can write an element a later one reads), runs the body
    /// on a copy, and joins the result into `head_{k+1}` together with every
    /// `continue` state of the pass. The join keeps `head_k`, so the heads
    /// ascend, and every component is finite for a program, so they stop. The
    /// equality check runs before the cap check, so a loop that converges on
    /// the last permitted pass has converged.
    ///
    /// The state after the loop is the final head, which stands for leaving
    /// when the index reaches the length after zero or more iterations, joined
    /// with every `break` state. Completions and unresolved entries from every
    /// pass are kept.
    fn execForOf(self: *FlowInterp, node: NodeIndex, st: *State) Error!void {
        st.path.complete = false;
        const arena = self.mem();
        const loop = self.ir_view.getForIter(node) orelse {
            _ = try self.missing(node);
            return;
        };
        // The parser builds every `for_of_stmt` with `is_for_in` false and
        // refuses `for-in`, whose iteration yields keys and not elements.
        if (loop.is_for_in) {
            try self.record(node, .for_of_stmt, .refused_by_parser);
            return;
        }
        const iterable = try self.eval(loop.iterable, st);
        // The loop count follows the length of the iterable, as the count of a callback loop does,
        // so the whole of the iterable counts and not only its own flow.
        self.markControl(st, node, try self.reach(st, &.{iterable}));
        const cap = @max(self.max_loop_passes, 1);

        var head = st.*;
        var breaks: std.ArrayList(State) = .empty;
        var pass: u32 = 0;
        while (true) : (pass +|= 1) {
            var body = head;
            const element = try self.readAll(head, iterable);
            try self.bindDeclared(&body, loop.binding, element, node, .for_of_stmt);

            const depth = self.loop_frames.items.len;
            try self.loop_frames.append(arena, .{});
            try self.exec(loop.body, &body);
            const frame = self.loop_frames.items[depth];
            self.loop_frames.shrinkRetainingCapacity(depth);

            try breaks.appendSlice(arena, frame.breaks.items);
            var next = try joinStates(arena, head, body);
            for (frame.continues.items) |parked| next = try joinStates(arena, next, parked);

            if (stateEql(next, head)) break;
            head = next;
            if (pass +| 1 >= cap) {
                try self.record(node, .for_of_stmt, .fixpoint_limit);
                break;
            }
        }

        var exit = head;
        for (breaks.items) |parked| exit = try joinStates(arena, exit, parked);
        st.* = exit;
    }

    /// A strong update of a declared binding, or a weak write to its capture
    /// cell when a closure captures it. Only function-local bindings are
    /// stored; a declaration of any other kind belongs to module state.
    fn bindDeclared(
        self: *FlowInterp,
        st: *State,
        binding: ir.BindingRef,
        v: Value,
        node: NodeIndex,
        tag: NodeTag,
    ) Error!void {
        switch (binding.kind) {
            .local, .argument => try self.storeLocal(st, packBindingKey(binding.scope_id, binding.slot), v),
            .global, .undeclared_global => if (self.persistent_globals) {
                try self.notePersistentGlobalWrite(node);
                try self.storeGlobal(st, binding.name_atom, v);
            } else try self.record(node, tag, .module_state_unmodeled),
            .upvalue => try self.record(node, tag, .module_state_unmodeled),
        }
    }
};

const DiagnosticLabel = enum { secret, credential, input };

fn sinkDiagnostic(event: SinkEvent, label: DiagnosticLabel) report_types.Diagnostic {
    const response = event.sink == .response_html or event.sink == .response_other or event.sink == .response_init;
    const log = event.sink == .log;
    const url = event.sink == .egress_url or event.sink == .egress_headers;
    const message = switch (event.sink) {
        .response_html, .response_other, .response_init => switch (label) {
            .secret => "secret data flows into response body or header",
            .credential => "credential data flows into response body or header",
            .input => "unvalidated user input in Response.html (potential XSS)",
        },
        .log => switch (label) {
            .secret => "secret data flows into console output",
            .credential => "credential data flows into console output",
            .input => "unvalidated user input in console output",
        },
        .egress_url => switch (label) {
            .secret => "secret data flows into fetchSync URL",
            .credential => "credential data flows into fetchSync URL",
            .input => "unvalidated user input flows into fetchSync URL",
        },
        .egress_body => switch (label) {
            .secret => "secret data flows into fetchSync request body",
            .credential => "credential data flows into fetchSync request body",
            .input => "unvalidated user input flows into fetchSync body",
        },
        .egress_headers => switch (label) {
            .secret => "secret data flows into fetchSync request headers",
            .credential => "credential data flows into fetchSync request headers",
            .input => "unvalidated user input flows into fetchSync request headers",
        },
        .egress_opaque => switch (label) {
            .secret => "secret data flows into a fetch options object",
            .credential => "credential data flows into a fetch options object",
            .input => "unvalidated user input flows into a fetch options object",
        },
    };
    const help = switch (event.sink) {
        .response_html, .response_other, .response_init => switch (label) {
            .secret => "env values are secret unless the policy lists the name in env.public; do not return them in responses",
            .credential => "auth tokens and JWT payloads should not be returned to clients",
            .input => "escape the input with escapeHtml() from zttp:text",
        },
        .log => switch (label) {
            .secret => "env values are secret unless the policy lists the name in env.public; do not log them",
            .credential => "auth tokens and JWTs must not be logged",
            .input => "validate user input before logging",
        },
        .egress_url => switch (label) {
            .secret => "secrets in URLs are logged by proxies and CDNs; pass secrets in headers or body instead",
            .credential => "pass auth tokens in headers, not URLs",
            .input => "validate user input before using it in an egress URL to avoid SSRF / request forgery",
        },
        .egress_body => switch (label) {
            .secret => "do not send env secrets to external services",
            .credential => "forwarding a caller's auth token to a third party can leak it; scope credentials per service",
            .input => "pass user input through validateJson() or validateObject() before sending to external services",
        },
        .egress_headers => switch (label) {
            .secret => "do not send env secrets to external services, even in headers",
            .credential => "forwarding a caller's auth token to a third party can leak it; scope credentials per service",
            .input => "validate user input before placing it in an egress header to avoid header injection / request forgery",
        },
        .egress_opaque => switch (label) {
            .secret => "build the options object at the call site so each field can be checked, and do not send env secrets to external services",
            .credential => "build the options object at the call site and avoid forwarding caller auth tokens to third parties",
            .input => "validate user input before sending it to an external service",
        },
    };
    var diagnostic: report_types.Diagnostic = .{
        .node = event.node,
        .kind = .unvalidated_input_in_egress,
        .severity = if (label == .secret or (label == .credential and log)) .err else .warning,
        .message = message,
        .help = help,
    };
    switch (label) {
        .secret => {
            if (response) diagnostic.kind = .secret_in_response else if (log) diagnostic.kind = .secret_in_log else if (url) diagnostic.kind = .secret_in_egress_url else diagnostic.kind = .secret_in_egress_body;
        },
        .credential => {
            if (response) diagnostic.kind = .credential_in_response else if (log) diagnostic.kind = .credential_in_log else if (url) diagnostic.kind = .credential_in_egress_url else diagnostic.kind = .credential_in_egress_body;
        },
        .input => {},
    }
    return diagnostic;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const JsParser = engine.parser.JsParser;
const pipeline_test = @import("pipeline.zig");
const diagnostic_projection_test = @import("diagnostic_projection.zig");

const secret: LabelSet = .{ .secret = true };

test "response diagnostic guidance follows the exposed label" {
    const cases = .{
        .{ DiagnosticLabel.secret, "secret data flows into response body or header", "env values are secret unless the policy lists the name in env.public; do not return them in responses" },
        .{ DiagnosticLabel.credential, "credential data flows into response body or header", "auth tokens and JWT payloads should not be returned to clients" },
        .{ DiagnosticLabel.input, "unvalidated user input in Response.html (potential XSS)", "escape the input with escapeHtml() from zttp:text" },
    };
    inline for (.{ InputSink.response_html, InputSink.response_other, InputSink.response_init }) |sink| {
        inline for (cases) |case| {
            const diagnostic = sinkDiagnostic(.{ .node = 0, .sink = sink, .reached = .{} }, case[0]);
            try testing.expectEqualStrings(case[1], diagnostic.message);
            try testing.expectEqualStrings(case[2], diagnostic.help.?);
        }
    }
}

/// A parsed source and the evaluator over it. The parser keeps a pointer to
/// the atom table, so the harness is heap allocated and never moves.
const Harness = struct {
    allocator: std.mem.Allocator,
    parser: JsParser,
    atoms: atom_table.AtomTable,
    captures: ?CaptureTable,
    interp: FlowInterp,

    fn create(allocator: std.mem.Allocator, source: []const u8) !*Harness {
        return createWith(allocator, source, true);
    }

    /// With `place_captures` false the evaluator gets no capture table, as a
    /// caller that has not wired the parser's scope analysis would.
    fn createWith(allocator: std.mem.Allocator, source: []const u8, place_captures: bool) !*Harness {
        const h = try allocator.create(Harness);
        errdefer allocator.destroy(h);
        h.allocator = allocator;
        h.atoms = atom_table.AtomTable.init(allocator);
        errdefer h.atoms.deinit();
        h.parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
        errdefer h.parser.deinit();
        h.parser.setAtomTable(&h.atoms);
        _ = try h.parser.parse();
        var pool = type_pool_mod.TypePool.init(allocator);
        defer pool.deinit(allocator);
        var env = type_env_mod.TypeEnv.init(allocator, &pool);
        defer env.deinit();
        try env.populateSourceTypes(.{ .direct = .{
            .module_path = "/app/flow-interp-test.ts",
            .store = &h.parser.type_store,
            .ir_view = IrView.fromIRStore(&h.parser.nodes, &h.parser.constants),
            .atoms = &h.atoms,
        } });
        try intrinsic_lowering.validateSource(allocator, &h.parser, &h.atoms, &env);
        h.captures = if (place_captures) try CaptureTable.init(allocator, &h.parser.scopes) else null;
        errdefer if (h.captures) |*table| table.deinit();
        const view = IrView.fromIRStore(&h.parser.nodes, &h.parser.constants);
        h.interp = FlowInterp.init(allocator, view, &h.atoms);
        if (h.captures) |*table| h.interp.captures = table;
        return h;
    }

    fn destroy(h: *Harness) void {
        const allocator = h.allocator;
        h.interp.deinit();
        if (h.captures) |*table| table.deinit();
        h.parser.deinit();
        h.atoms.deinit();
        allocator.destroy(h);
    }

    fn nameOf(h: *Harness, atom_idx: u16) ?[]const u8 {
        return atom_table.AtomTable.nameOf(&h.atoms, atom_idx);
    }

    /// The first function declaration called `name`, at any depth.
    fn find(h: *Harness, name: []const u8) !NodeIndex {
        const view = h.interp.ir_view;
        var i: usize = 0;
        while (i < view.nodeCount()) : (i += 1) {
            const idx: NodeIndex = @intCast(i);
            if ((view.getTag(idx) orelse continue) != .function_decl) continue;
            const decl = view.getVarDecl(idx) orelse continue;
            const found = h.nameOf(decl.binding.name_atom) orelse continue;
            if (std.mem.eql(u8, found, name)) return idx;
        }
        return error.FunctionNotFound;
    }

    fn analyze(h: *Harness, name: []const u8, params: []const Value) !FunctionResult {
        return h.interp.analyzeFunction(try h.find(name), params);
    }
};

const secret_value = Value.labelled(secret);

/// Analyze `f` in `source` and return its result. The harness is returned for
/// the caller to destroy, because the result lives in its arena.
const Run = struct {
    harness: *Harness,
    result: FunctionResult,

    fn deinit(run: Run) void {
        run.harness.destroy();
    }

    fn returnedLabels(run: Run) LabelSet {
        return (run.result.returned orelse return .empty).labels;
    }
};

fn analyzeSource(source: []const u8, name: []const u8, params: []const Value) !Run {
    const h = try Harness.create(testing.allocator, source);
    errdefer h.destroy();
    return .{ .harness = h, .result = try h.analyze(name, params) };
}

/// Require that the parser refuses `source` with ZTS069, the shadowing refusal.
fn expectShadowRefused(source: []const u8) !void {
    var atoms = atom_table.AtomTable.init(testing.allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(testing.allocator, testing.allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getProjectedErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("ZTS069", diagnostic_catalog.parserCode(errors[0].kind));
}

/// Run `f` and require a fully resolved result whose returned labels have the
/// secret flag set or clear.
fn expectSecret(source: []const u8, params: []const Value, expected: bool) !void {
    const r = try analyzeSource(source, "f", params);
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(expected, r.returnedLabels().secret);
    if (!expected) try testing.expect(r.returnedLabels().isEmpty());
}

test "a literal returns clean and a parameter seeded secret returns secret" {
    try expectSecret("function f(s) { return \"lit\"; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return s; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return s; }", &.{Value.clean}, false);
}

test "each operand position of a binary operator carries its label" {
    const secret_then_clean = [_]Value{ secret_value, Value.clean };
    const clean_then_secret = [_]Value{ Value.clean, secret_value };
    const clean_both = [_]Value{ Value.clean, Value.clean };
    try expectSecret("function f(s) { return s + 1; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return 1 + s; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return s > 3; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return 3 > s; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return -s; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return !s; }", &.{secret_value}, true);
    try expectSecret("function f(a, b) { return a + b; }", &secret_then_clean, true);
    try expectSecret("function f(a, b) { return a + b; }", &clean_then_secret, true);
    try expectSecret("function f(a, b) { return a + b; }", &clean_both, false);
    try expectSecret("function f(s) { return 1 + 2; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return -1; }", &.{secret_value}, false);
}

test "logical operators join both operands and keep the right operand's write" {
    const secret_then_clean = [_]Value{ secret_value, Value.clean };
    const clean_then_secret = [_]Value{ Value.clean, secret_value };
    const clean_both = [_]Value{ Value.clean, Value.clean };
    inline for (.{ "&&", "||", "??" }) |op| {
        const source = "function f(a, b) { return a " ++ op ++ " b; }";
        try expectSecret(source, &secret_then_clean, true);
        try expectSecret(source, &clean_then_secret, true);
        try expectSecret(source, &clean_both, false);
    }

    // The write sits in the right operand and the left operand may skip it,
    // so the exit state holds it on the joined path.
    const store = "function store(t, v) { t.x = v; return true; } ";
    const write = store ++ "function f(a, s) { const h = {}; a && store(h, s); return h; }";
    const r = try analyzeSource(write, "f", &.{ Value.clean, secret_value });
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    const seen = try r.harness.interp.readAll(r.result.exit, r.result.returned.?);
    try testing.expect(seen.labels.secret);

    const clean_write = store ++ "function f(a, s) { const h = {}; a && store(h, \"c\"); return h; }";
    const c = try analyzeSource(clean_write, "f", &.{ Value.clean, secret_value });
    defer c.deinit();
    const unseen = try c.harness.interp.readAll(c.result.exit, c.result.returned.?);
    try testing.expect(unseen.labels.isEmpty());
}

test "a ternary carries a secret from either arm and from either arm's write" {
    const arm_a = [_]Value{ Value.clean, secret_value, Value.clean };
    const arm_b = [_]Value{ Value.clean, Value.clean, secret_value };
    const source = "function f(c, a, b) { return c ? a : b; }";
    try expectSecret(source, &arm_a, true);
    try expectSecret(source, &arm_b, true);
    try expectSecret(source, &.{ Value.clean, Value.clean, Value.clean }, false);

    const setters = "function setX(t, v) { t.x = v; return 0; } function setY(t, v) { t.y = v; return 0; } ";
    const then_write = setters ++ "function f(c, s) { const h = {}; c ? setX(h, s) : setY(h, \"k\"); return h; }";
    const else_write = setters ++ "function f(c, s) { const h = {}; c ? setX(h, \"k\") : setY(h, s); return h; }";
    const both_clean = setters ++ "function f(c, s) { const h = {}; c ? setX(h, \"k\") : setY(h, \"j\"); return h; }";
    inline for (.{ then_write, else_write, both_clean }, .{ true, true, false }) |src, leaks| {
        const r = try analyzeSource(src, "f", &.{ Value.clean, secret_value });
        defer r.deinit();
        try testing.expect(!r.result.cleared);
        const seen = try r.harness.interp.readAll(r.result.exit, r.result.returned.?);
        try testing.expectEqual(leaks, seen.labels.secret);
    }
}

test "an if joins its branches and keeps the raw value of either path" {
    const raw = [_]Value{ Value.clean, secret_value };
    // The P0 shape: the raw value arrives in one branch.
    try expectSecret(
        "function f(c, raw) { let x = \"clean\"; if (c) { x = raw; } else { x = \"clean2\"; } return x; }",
        &raw,
        true,
    );
    try expectSecret(
        "function f(c, raw) { let x = \"clean\"; if (c) { x = \"clean2\"; } else { x = raw; } return x; }",
        &raw,
        true,
    );
    // The raw value is in the initializer and one branch overwrites it.
    try expectSecret(
        "function f(c, raw) { let x = raw; if (c) { x = \"clean\"; } return x; }",
        &raw,
        true,
    );
    try expectSecret(
        "function f(c, raw) { let x = raw; if (c) { x = \"a\"; } else { x = \"b\"; } return x; }",
        &raw,
        false,
    );
    try expectSecret(
        "function f(c, raw) { let x = \"clean\"; if (c) { x = \"a\"; } else { x = \"b\"; } return x; }",
        &raw,
        false,
    );
}

test "an array literal carries its element and the key that selects it" {
    try expectSecret("function f(s) { return [s][0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [s][0]; }", &.{Value.clean}, false);
    try expectSecret("function f(i) { return [\"a\", \"b\"][i]; }", &.{secret_value}, true);
    try expectSecret("function f(i) { return [\"a\", \"b\"][i]; }", &.{Value.clean}, false);
    try expectSecret("function f(s) { return [\"a\", \"b\"][0]; }", &.{secret_value}, false);
}

test "typed alias write is visible through the original name" {
    try expectTypedFlowReport(
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  const original: { value: string } = { value: "public" };
        \\  const alias = original;
        \\  const value = env("FIXTURE_ALIAS");
        \\  if (value === undefined) { return Response.text("absent"); }
        \\  alias.value = value;
        \\  return Response.text(original.value);
        \\}
    , &.{}, .{ .no_secret_leakage = false }, .{
        .kind = .secret_in_response,
        .code = "ZTS400",
        .message = "secret data flows into response body or header",
        .line = 8,
        .column = 23,
        .witness = .env_present,
    });
}

test "a write through an alias is visible through the other name" {
    const through_variable =
        "function f(s) { const a = [\"x\"]; const b = a; b[0] = s; return a[0]; }";
    const through_field =
        "function f(s) { const a = [\"x\"]; const h = { items: a }; h.items[0] = s; return a[0]; }";
    const other_array =
        "function f(s) { const a = [\"x\"]; const c = [\"y\"]; c[0] = s; return a[0]; }";
    const overwritten =
        "function f(s) { const a = [\"x\"]; a[0] = s; a[0] = \"c\"; return a[0]; }";
    const clean_only =
        "function f(s) { const a = [\"x\"]; a[0] = \"c\"; a[0] = \"d\"; return a[0]; }";
    try expectSecret(through_variable, &.{secret_value}, true);
    try expectSecret(through_variable, &.{Value.clean}, false);
    try expectSecret(through_field, &.{secret_value}, true);
    try expectSecret(through_field, &.{Value.clean}, false);
    // Separate allocation sites stay separate.
    try expectSecret(other_array, &.{secret_value}, false);
    // A weak update never removes a label from a cell.
    try expectSecret(overwritten, &.{secret_value}, true);
    try expectSecret(clean_only, &.{secret_value}, false);
}

test "a static read sees one field and a dynamic read sees every field" {
    try expectSecret("function f(s) { return { a: s, b: \"x\" }.b; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return { a: s, b: \"x\" }.a; }", &.{secret_value}, true);
    try expectSecret("function f(s, k) { const o = { a: s, b: \"x\" }; return o[k]; }", &.{ secret_value, Value.clean }, true);
    try expectSecret("function f(s, k) { const o = { a: s, b: \"x\" }; return o[\"b\"]; }", &.{ secret_value, Value.clean }, false);
    try expectSecret("function f(s, k) { const o = { a: \"y\", b: \"x\" }; return o[k]; }", &.{ secret_value, Value.clean }, false);
}

test "receiver and key labels travel with a read and a write" {
    const read_labelled_key = "function f(s) { const a = []; const table = [a]; return table[s][0]; }";
    try expectSecret(read_labelled_key, &.{secret_value}, true);
    try expectSecret(read_labelled_key, &.{Value.clean}, false);

    // The read at a labelled key may return a method of `table` (the key may
    // name one), a function object that every request shares. So the write
    // through it is a shared-state write, and the label still reaches `a.x`.
    const write_through_key = "function f(s) { const a = {}; const table = [a]; table[s].x = \"X\"; return a.x; }";
    inline for (.{ secret_value, Value.clean }, .{ true, false }) |seed, leaks| {
        const r = try analyzeSource(write_through_key, "f", &.{seed});
        defer r.deinit();
        try expectUnresolved(r.result, .assignment, .module_state_unmodeled);
        try testing.expectEqual(leaks, r.returnedLabels().secret);
    }

    // A write at a labelled key stores the key's label in the cell it picks.
    const write_at_key = "function f(s) { const t = [\"a\"]; t[s] = \"X\"; return t[0]; }";
    try expectSecret(write_at_key, &.{secret_value}, true);
    try expectSecret(write_at_key, &.{Value.clean}, false);

    // A property of a labelled value carries the label.
    try expectSecret("function f(s) { return s.length; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return s.length; }", &.{Value.clean}, false);
}

test "a spread copies its source's cells and labels" {
    try expectSecret("function f(s) { return [...[s]][0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [...[s]][0]; }", &.{Value.clean}, false);
    try expectSecret("function f(s) { return { ...{ a: s } }.a; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return { ...{ a: \"c\" } }.a; }", &.{secret_value}, false);
    const labelled_source = "function f(s) { const table = [{ x: \"c\" }]; return { ...table[s] }.x; }";
    try expectSecret(labelled_source, &.{secret_value}, true);
    try expectSecret(labelled_source, &.{Value.clean}, false);
    // A labelled value with no cells still taints what it spreads into.
    try expectSecret("function f(s) { return { ...s }.x; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [...s][0]; }", &.{secret_value}, true);
}

test "a function value is a mutable object" {
    const source = "function zero() { return 0; } function f(s) { const g = zero; g.x = s; return g.x; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(source, &.{Value.clean}, false);

    // The value of a function names its body.
    const r = try analyzeSource("function zero() { return 0; } function f() { const g = zero; return g; }", "f", &.{});
    defer r.deinit();
    const returned = r.result.returned.?;
    try testing.expectEqual(@as(usize, 1), returned.callables.len);
    try testing.expectEqual(@as(usize, 1), returned.origins.len);
    try testing.expectEqual(SiteKind.function, returned.origins[0].kind);
}

test "an unnamed origin and a named origin see each other's writes" {
    const known = [_]SiteKey{.{ .kind = .request, .node = 1, .context = 0 }};
    const unnamed: Value = .{ .origins_top = true };
    const named: Value = .{ .origins = &known };
    const params = [_]Value{ unnamed, named, secret_value };

    // A write through the unnamed target reaches a static read of a named one.
    try expectSecret("function f(p, q, s) { p.x = s; return q.x; }", &params, true);
    // The static read of another name does not see it.
    try expectSecret("function f(p, q, s) { p.x = s; return q.y; }", &params, false);
    // And the reverse: a read through the unnamed target sees every site.
    try expectSecret("function f(p, q, s) { q.x = s; return p.x; }", &params, true);
    try expectSecret("function f(p, q, s) { q.y = \"c\"; return p.x; }", &params, false);
    // A dynamic read through the named origin sees every top cell.
    try expectSecret("function f(p, q, s, k) { p.x = s; return q[k]; }", &.{ unnamed, named, secret_value, Value.clean }, true);
}

test "a bare assert halts with clean" {
    const bare = try analyzeSource("import { assert } from \"zttp:core\"; function f(c, s) { assert(c); return \"ok\"; }", "f", &.{ Value.clean, secret_value });
    defer bare.deinit();
    try testing.expect(!bare.result.cleared);
    try testing.expectEqual(@as(usize, 2), bare.result.completions.len);
    try testing.expectEqual(CompletionKind.halt, bare.result.completions[0].kind);
    try testing.expect(bare.result.completions[0].value.?.labels.isEmpty());
    try testing.expect(bare.returnedLabels().isEmpty());
}

test "the exit state joins a returning branch's writes with the fallthrough" {
    const source = "function f(c, s) { const h = {}; if (c) { h.x = s; return 1; } return h; }";
    const r = try analyzeSource(source, "f", &.{ Value.clean, secret_value });
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(@as(usize, 2), r.result.completions.len);
    // The returned `h` is only the fallthrough value, but the write sits in
    // the state of the branch that returned.
    const seen = try r.harness.interp.readAll(r.result.exit, r.result.returned.?);
    try testing.expect(seen.labels.secret);

    const clean = "function f(c, s) { const h = {}; if (c) { h.x = \"k\"; return 1; } return h; }";
    const c = try analyzeSource(clean, "f", &.{ Value.clean, secret_value });
    defer c.deinit();
    const unseen = try c.harness.interp.readAll(c.result.exit, c.result.returned.?);
    try testing.expect(unseen.labels.isEmpty());
}

/// Require that the parser refuses `source` with one `code` at `column` of line 1.
fn expectParserRefused(source: []const u8, code: []const u8, column: u32) !void {
    var atoms = atom_table.AtomTable.init(testing.allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(testing.allocator, testing.allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getProjectedErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(code, diagnostic_catalog.parserCode(errors[0].kind));
    try testing.expectEqual(@as(u32, 1), errors[0].location.line);
    try testing.expectEqual(column, errors[0].location.column);
}

test "a function declaration inside a function body is refused with ZTS071" {
    try expectParserRefused("function f() { function g() { return 1; } const r = g; return r; }", "ZTS071", 16);
    try expectParserRefused("function f() { const r = g; function g() { return 1; } return r; }", "ZTS071", 29);
}

test "an arrow function bound to a name is refused with ZTS072" {
    try expectParserRefused("function f(s) { const g = () => s; return g(); }", "ZTS072", 27);
}

test "a callback that writes a binding of its enclosing function is refused with ZTS073" {
    try expectParserRefused("function f(s) { const o = { v: \"c\" }; return [s].map((x) => { o.v = x; return x; }); }", "ZTS073", 63);
    try expectParserRefused("function f(s) { const a = [\"c\"]; return [s].map((x) => { a.push(x); return x; }); }", "ZTS073", 58);
}

test "a local read with no declaration behind it is unresolved" {
    var store = ir.IRStore.init(testing.allocator);
    defer store.deinit();
    var constants = ir.ConstantPool.init(testing.allocator);
    defer constants.deinit();
    const binding: ir.BindingRef = .{ .scope_id = 3, .slot = 1, .name_atom = 0, .kind = .local };
    const node = try store.addIdentifier(.{ .line = 1, .column = 1, .offset = 0 }, binding);
    var interp = FlowInterp.init(testing.allocator, IrView.fromIRStore(&store, &constants), null);
    defer interp.deinit();

    var st: State = .{};
    const unseen = try interp.eval(node, &st);
    try testing.expect(unseen.labels.unknown);
    try expectUnresolved(try interp.finish(st), .identifier, .read_before_declaration);

    // The contrast: a binding that a declaration stored reads as stored.
    var declared: State = .{};
    try declared.env.put(interp.mem(), packBindingKey(3, 1), Value.clean);
    const seen = try interp.eval(node, &declared);
    try testing.expect(seen.labels.isEmpty());
    try testing.expectEqual(@as(usize, 0), interp.unresolved_list.items.len);
}

test "compiler intrinsic imports require no runtime flow binding" {
    const harness = try Harness.create(
        testing.allocator,
        "import { nominal } from \"zttp\\x3acore\"; function handler() { return \"ok\"; }",
    );
    defer harness.destroy();
    const result = try harness.interp.analyzeHandler(try harness.find("handler"));

    try testing.expect(!result.cleared);
    try testing.expect((result.returned orelse return error.MissingReturn).labels.isEmpty());
}

test "unknown and same-name foreign imports remain unresolved flow bindings" {
    const unknown = try Harness.create(
        testing.allocator,
        "import { missing } from \"zttp:core\"; function handler() { return \"ok\"; }",
    );
    defer unknown.destroy();
    try expectUnresolved(
        try unknown.interp.analyzeHandler(try unknown.find("handler")),
        .import_decl,
        .module_graph_gap,
    );

    const foreign = try Harness.create(
        testing.allocator,
        "import { nominal } from \"zttp:auth\"; function handler() { return \"ok\"; }",
    );
    defer foreign.destroy();
    try expectUnresolved(
        try foreign.interp.analyzeHandler(try foreign.find("handler")),
        .import_decl,
        .module_graph_gap,
    );
}

fn expectUnresolved(result: FunctionResult, tag: NodeTag, owner: Owner) !void {
    try testing.expect(result.cleared);
    for (result.unresolved) |entry| {
        if (entry.tag == tag and entry.owner == owner) return;
    }
    return error.UnresolvedEntryNotFound;
}

test "a call clears the result with its owner, and a nested pattern does not" {
    // A callee with no function in it is the runtime's `NotCallable`, which
    // has no operation rule.
    const call = try analyzeSource("function f(g) { return g(1); }", "f", &.{Value.clean});
    defer call.deinit();
    try expectUnresolved(call.result, .call, .no_operation_rule);
    try testing.expect(call.result.returned.?.labels.unknown);

    // A nested pattern binds below the first level, so it resolves.
    const nested = "import { match } from \"zttp:core\"; function f(s) { const o = { a: { b: s } }; return match(o).with({ a: {} }, (selected) => { const v = selected.a.b; return v; }).otherwise(() => 0); }";
    try expectSecret(nested, &.{secret_value}, true);
    try expectSecret(nested, &.{Value.clean}, false);

    // The contrast: the same shapes without the construct stay resolved.
    const plain = try analyzeSource("function f(x) { return x; }", "f", &.{Value.clean});
    defer plain.deinit();
    try testing.expect(!plain.result.cleared);
}

test "match arms join and a record pattern binding reads its own field" {
    const bound = "import { match } from \"zttp:core\"; function f(s) { const o = { kind: \"a\", text: s }; return match(o).with({ kind: \"a\" }, (selected) => { const text = selected.text; return text; }).otherwise(() => \"k\"); }";
    try expectSecret(bound, &.{secret_value}, true);
    try expectSecret(bound, &.{Value.clean}, false);

    // The binding reads `text`, not the neighbouring field.
    const other_field = "import { match } from \"zttp:core\"; function f(s) { const o = { kind: \"a\", text: \"c\", other: s }; return match(o).with({ kind: \"a\" }, (selected) => { const text = selected.text; return text; }).otherwise(() => \"k\"); }";
    try expectSecret(other_field, &.{secret_value}, false);

    // The default arm contributes to the join.
    const default_arm = "import { match } from \"zttp:core\"; function f(s, x) { return match(x).with(\"a\", () => \"c\").otherwise(() => s); }";
    try expectSecret(default_arm, &.{ secret_value, Value.clean }, true);
    const first_arm = "import { match } from \"zttp:core\"; function f(s, x) { return match(x).with(\"a\", () => s).otherwise(() => \"c\"); }";
    try expectSecret(first_arm, &.{ secret_value, Value.clean }, true);
    try expectSecret(first_arm, &.{ Value.clean, Value.clean }, false);

    // Without a default the runtime answers `undefined` on no match, so the
    // join includes a clean path and keeps the labels of the arms.
    const no_default = "import { match } from \"zttp:core\"; function f(s, x) { return match(x).with(\"a\", () => s).with(\"b\", () => \"c\").exhaustive(); }";
    try expectSecret(no_default, &.{ secret_value, Value.clean }, true);
}

// --- nested match patterns (P6a) ---

test "a nested record pattern binds its field and not a neighbour" {
    const source = "import { match } from \"zttp:core\"; function f(s) { const x = { a: { b: s } }; return match(x).with({ a: {} }, (selected) => { const v = selected.a.b; return v; }).otherwise(() => \"c\"); }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(source, &.{Value.clean}, false);

    const neighbour = "import { match } from \"zttp:core\"; function f(s) { const x = { a: { b: \"c\", z: s } }; return match(x).with({ a: {} }, (selected) => { const v = selected.a.b; return v; }).otherwise(() => \"c\"); }";
    try expectSecret(neighbour, &.{secret_value}, false);
}

test "an array pattern binds through an element record pattern" {
    const source = "import { match } from \"zttp:core\"; function f(s) { const x = [{ k: s }]; return match(x).with([{}], (selected) => { const v = selected[0].k; return v; }).otherwise(() => \"c\"); }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(source, &.{Value.clean}, false);
}

test "a pattern nested in a record field or an array element binds" {
    const in_field = "import { match } from \"zttp:core\"; function f(s) { const x = { a: [{ b: s }] }; return match(x).with({ a: [{}] }, (selected) => { const v = selected.a[0].b; return v; }).otherwise(() => \"c\"); }";
    try expectSecret(in_field, &.{secret_value}, true);
    try expectSecret(in_field, &.{Value.clean}, false);

    const in_element = "import { match } from \"zttp:core\"; function f(s) { const x = [[{ b: s }]]; return match(x).with([[{}]], (selected) => { const v = selected[0][0].b; return v; }).otherwise(() => \"c\"); }";
    try expectSecret(in_element, &.{secret_value}, true);
    try expectSecret(in_element, &.{Value.clean}, false);
}

test "a hole and a literal element bind nothing and the arm still evaluates" {
    const holes = [_][]const u8{
        // The arm body reads a parameter, so the arm runs.
        "import { match, P } from \"zttp:core\"; function f(s, x) { return match(x).with([P.any, \"a\"], () => s).otherwise(() => \"c\"); }",
        "import { match, P } from \"zttp:core\"; function f(s, x) { return match(x).with([\"a\", P.any, {}], () => s).otherwise(() => \"c\"); }",
    };
    for (holes) |source| {
        const r = try analyzeSource(source, "f", &.{ secret_value, Value.clean });
        defer r.deinit();
        try testing.expect(!r.result.cleared);
        try testing.expectEqual(@as(usize, 0), r.result.unresolved.len);
        try testing.expect(r.returnedLabels().secret);
    }

    // A secret in the discriminant reaches no binding, because the hole and
    // the literal bind none.
    const unbound = "import { match, P } from \"zttp:core\"; function f(s) { const x = [s, \"a\"]; return match(x).with([P.any, \"a\"], () => \"d\").otherwise(() => \"c\"); }";
    const r = try analyzeSource(unbound, "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(@as(usize, 0), r.result.unresolved.len);
    try testing.expect(r.returnedLabels().isEmpty());
}

test "a binding declared without an initializer is clean" {
    const source = "function f(s, c) { if (c) { const a = s; } if (c) { let b = undefined; return b; } return \"end\"; }";
    const r = try analyzeSource(source, "f", &.{ secret_value, Value.clean });
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expect(r.returnedLabels().isEmpty());
}

// --- loops (P3) ---
//
// These sources are internal evaluator fixtures, not checked modules: several
// mutate the array they iterate, which the strict checker refuses.

const xs_secret = [_]Value{ Value.clean, secret_value };

test "a loop-carried value needs a second pass" {
    const body = "{ out[0] = r; r = s; }";
    const carried = "function f(xs, s) { let r = \"c\"; const out = [\"x\"]; for (const v of xs) " ++ body ++ " return out[0]; }";
    const clean = "function f(xs, s) { let r = \"c\"; const out = [\"x\"]; for (const v of xs) { out[0] = r; r = \"d\"; } return out[0]; }";
    try expectSecret(carried, &xs_secret, true);
    try expectSecret(clean, &xs_secret, false);
}

test "a write to a later element of the iterated array reaches the next iteration" {
    try expectSecret(
        "function f(s) { const a = [\"x\", \"y\"]; let r = \"c\"; for (const v of a) { r = v; a[1] = s; } return r; }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function f(s) { const a = [\"x\", \"y\"]; let r = \"c\"; for (const v of a) { r = v; a[1] = \"z\"; } return r; }",
        &.{secret_value},
        false,
    );
}

test "a loop may run zero times" {
    try expectSecret("function f(xs, s) { let r = s; for (const v of xs) { r = \"c\"; } return r; }", &xs_secret, true);
    try expectSecret("function f(xs, s) { let r = \"d\"; for (const v of xs) { r = \"c\"; } return r; }", &xs_secret, false);
}

test "break reaches the exit and code after it is dead" {
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; for (const v of xs) { if (v) { r = s; break; } r = \"d\"; } return r; }",
        &xs_secret,
        true,
    );
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; for (const v of xs) { if (v) { r = \"d\"; break; } r = \"d\"; } return r; }",
        &xs_secret,
        false,
    );
    try expectSecret("function f(xs, s) { let r = \"c\"; for (const v of xs) { break; r = s; } return r; }", &xs_secret, false);
}

test "continue reaches the head and skips the rest of the body" {
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; const o = {}; for (const v of xs) { o.x = r; if (v) { r = s; continue; } } return o.x; }",
        &xs_secret,
        true,
    );
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; const o = {}; for (const v of xs) { o.x = r; if (v) { r = \"d\"; continue; } } return o.x; }",
        &xs_secret,
        false,
    );
    try expectSecret("function f(xs, s) { let r = \"c\"; for (const v of xs) { continue; r = s; } return r; }", &xs_secret, false);
}

test "a return in the first pass carries the element" {
    try expectSecret("function f(s) { const a = [s]; for (const v of a) { return v; } return \"c\"; }", &.{secret_value}, true);
    try expectSecret("function f(s) { const a = [\"x\"]; for (const v of a) { return v; } return \"c\"; }", &.{secret_value}, false);
}

test "a return in a later pass is kept with the first pass's completion" {
    const returns = "function f(s) { let r = \"c\"; for (const stop of [false, true]) { if (stop) { return r; } r = s; } return \"c\"; }";
    const r = try analyzeSource(returns, "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expect(r.returnedLabels().secret);
    // The first pass returns the clean `r` and the second the joined one:
    // both stay, ahead of the final return.
    try testing.expectEqual(@as(usize, 3), r.result.completions.len);
    try testing.expect(r.result.completions[0].value.?.labels.isEmpty());
    try testing.expect(r.result.completions[1].value.?.labels.secret);

    try expectSecret(
        "function f(s) { let r = \"c\"; for (const stop of [false, true]) { if (stop) { return r; } r = \"d\"; } return \"c\"; }",
        &.{secret_value},
        false,
    );
}

test "a labelled primitive iterable labels the loop variable" {
    const source = "function f(s) { let r = \"c\"; for (const ch of s) { r = ch; } return r; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(source, &.{Value.clean}, false);
}

test "break and continue act on the innermost loop only" {
    // The inner break leaves the inner loop, and the outer loop runs again.
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; let t = \"c\"; for (const a of xs) { r = t; for (const b of xs) { t = s; break; } } return r; }",
        &xs_secret,
        true,
    );
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; let t = \"c\"; for (const a of xs) { r = t; for (const b of xs) { t = \"d\"; break; } } return r; }",
        &xs_secret,
        false,
    );
    // The inner continue stays in the inner loop.
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; for (const a of xs) { let u = \"c\"; for (const b of xs) { r = u; u = s; continue; } } return r; }",
        &xs_secret,
        true,
    );
    try expectSecret(
        "function f(xs, s) { let r = \"c\"; for (const a of xs) { let u = \"c\"; for (const b of xs) { r = u; u = \"d\"; continue; } } return r; }",
        &xs_secret,
        false,
    );
    // An inner break or continue does not feed the outer loop's own exit or
    // head: `x` is overwritten after the inner loop on every path.
    try expectSecret(
        "function f(xs, s) { let x = \"c\"; for (const a of xs) { x = s; for (const b of xs) { break; } x = \"d\"; } return x; }",
        &xs_secret,
        false,
    );
    try expectSecret(
        "function f(xs, s) { let x = \"c\"; for (const a of xs) { x = s; for (const b of xs) { continue; } x = \"d\"; } return x; }",
        &xs_secret,
        false,
    );
}

test "the loop variable keeps the origins of the element" {
    const source = "function f(s) { const item = { x: \"c\" }; for (const v of [item]) { v.x = s; return item.x; } return \"c\"; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(
        "function f(s) { const item = { x: \"c\" }; for (const v of [item]) { v.x = \"d\"; return item.x; } return \"c\"; }",
        &.{secret_value},
        false,
    );
}

test "a change that reaches only a heap summary keeps the loop running" {
    const source = "function f(s) { const a = [\"c\"]; const b = [\"c\"]; const c = [\"c\"]; for (const v of [\"c\", \"c\", \"c\"]) { a[0] = b[0]; b[0] = c[0]; c[0] = s; } return a[0]; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(
        "function f(s) { const a = [\"c\"]; const b = [\"c\"]; const c = [\"c\"]; for (const v of [\"c\", \"c\", \"c\"]) { a[0] = b[0]; b[0] = c[0]; c[0] = \"d\"; } return a[0]; }",
        &.{secret_value},
        false,
    );
}

test "a change that reaches only the origins keeps the loop running" {
    const source = "function f(s) { const p = { x: \"c\" }; const q = { x: s }; let m = p; let n = p; for (const v of [\"c\", \"c\"]) { m = n; n = q; } return m.x; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(
        "function f(s) { const p = { x: \"c\" }; const q = { x: \"d\" }; let m = p; let n = p; for (const v of [\"c\", \"c\"]) { m = n; n = q; } return m.x; }",
        &.{secret_value},
        false,
    );
}

test "the iterable is evaluated once" {
    try expectSecret(
        "function f(s) { let a = [\"c\"]; let r = \"c\"; for (const v of a) { r = v; a = [s]; } return r; }",
        &.{secret_value},
        false,
    );
    try expectSecret(
        "function f(s) { let a = [\"c\"]; let r = \"c\"; for (const v of a) { r = v; a[0] = s; } return r; }",
        &.{secret_value},
        true,
    );
}

test "a loop that reaches the pass cap clears the result" {
    const source = "function f(xs, s) { let r = \"c\"; const out = [\"x\"]; for (const v of xs) { out[0] = r; r = s; } return out[0]; }";

    const capped = try Harness.create(testing.allocator, source);
    defer capped.destroy();
    capped.interp.max_loop_passes = 1;
    const one = try capped.analyze("f", &xs_secret);
    try expectUnresolved(one, .for_of_stmt, .fixpoint_limit);
    try testing.expect(one.cleared);

    // A cap below 1 is treated as 1.
    const zero = try Harness.create(testing.allocator, source);
    defer zero.destroy();
    zero.interp.max_loop_passes = 0;
    try expectUnresolved(try zero.analyze("f", &xs_secret), .for_of_stmt, .fixpoint_limit);

    // The loop needs three passes: two change the head, the third confirms it.
    // Convergence on the last permitted pass is convergence.
    const short = try Harness.create(testing.allocator, source);
    defer short.destroy();
    short.interp.max_loop_passes = 2;
    try expectUnresolved(try short.analyze("f", &xs_secret), .for_of_stmt, .fixpoint_limit);

    const exact = try Harness.create(testing.allocator, source);
    defer exact.destroy();
    exact.interp.max_loop_passes = 3;
    const three = try exact.analyze("f", &xs_secret);
    try testing.expect(!three.cleared);
    try testing.expectEqual(@as(usize, 0), three.unresolved.len);

    const roomy = try analyzeSource(source, "f", &xs_secret);
    defer roomy.deinit();
    try testing.expect(!roomy.result.cleared);
    try testing.expectEqual(@as(usize, 0), roomy.result.unresolved.len);
    try testing.expect(roomy.returnedLabels().secret);
}

test "a break or continue with no loop frame is unresolved" {
    inline for (.{ NodeTag.break_stmt, NodeTag.continue_stmt }) |tag| {
        var store = ir.IRStore.init(testing.allocator);
        defer store.deinit();
        var constants = ir.ConstantPool.init(testing.allocator);
        defer constants.deinit();
        _ = try store.addNode(tag, .{ .line = 1, .column = 1, .offset = 0 }, .{ .a = 0, .b = 0 });
        var interp = FlowInterp.init(testing.allocator, IrView.fromIRStore(&store, &constants), null);
        defer interp.deinit();
        var st: State = .{};
        try interp.exec(0, &st);
        try testing.expect(!st.reachable);
        const result = try interp.finish(st);
        try expectUnresolved(result, tag, .refused_by_parser);
    }
}

test "a change that reaches only the top cell keeps the loop running" {
    // `p` stands for an object of unknown origin, so its writes land in the
    // top cell. Every read also sees the top cell, so the loop variable would
    // change one pass after it. Iterating the labelled `s` makes it secret from
    // the first pass without a heap site that `p` could alias, so the second
    // pass changes only `top_cell.a`.
    const p: Value = .{ .origins_top = true };
    try expectSecret(
        "function f(p, s) { for (const v of s) { p.a = p.b; p.b = s; } return p.a; }",
        &.{ p, secret_value },
        true,
    );
    try expectSecret(
        "function f(p, s) { for (const v of s) { p.a = p.b; p.b = \"d\"; } return p.a; }",
        &.{ p, secret_value },
        false,
    );
}

test "a for_of_stmt marked for-in is refused" {
    var store = ir.IRStore.init(testing.allocator);
    defer store.deinit();
    var constants = ir.ConstantPool.init(testing.allocator);
    defer constants.deinit();
    // [binding, iterable, flags, body] with flag bit 0 set: a for-in. The
    // guard runs before the iterable and the body are read.
    const extra = try store.addExtra(&.{ 0, 0, 1, 0 });
    const node = try store.addNode(.for_of_stmt, .{ .line = 1, .column = 1, .offset = 0 }, .{ .a = extra, .b = 0 });
    var interp = FlowInterp.init(testing.allocator, IrView.fromIRStore(&store, &constants), null);
    defer interp.deinit();
    var st: State = .{};
    try interp.exec(node, &st);
    const result = try interp.finish(st);
    try expectUnresolved(result, .for_of_stmt, .refused_by_parser);
}

test "parameter values are canonicalized and copied" {
    const a: SiteKey = .{ .kind = .request, .node = 1, .context = 0 };
    const b: SiteKey = .{ .kind = .request, .node = 2, .context = 0 };
    const source = "function f(p) { return p; }";

    const ordered = [_]SiteKey{ a, b };
    const first = try analyzeSource(source, "f", &.{.{ .origins = &ordered, .callables = &.{ 3, 7 } }});
    defer first.deinit();

    // The same set, reversed and with duplicates.
    const shuffled = [_]SiteKey{ b, a, b, a };
    const second = try analyzeSource(source, "f", &.{.{ .origins = &shuffled, .callables = &.{ 7, 3, 7 } }});
    defer second.deinit();
    try testing.expect(valueEql(first.result.returned.?, second.result.returned.?));
    try testing.expectEqual(@as(usize, 2), second.result.returned.?.origins.len);
    try testing.expectEqual(@as(usize, 2), second.result.returned.?.callables.len);

    // A different set is a different value.
    const only_a = [_]SiteKey{a};
    const third = try analyzeSource(source, "f", &.{.{ .origins = &only_a, .callables = &.{ 3, 7 } }});
    defer third.deinit();
    try testing.expect(!valueEql(first.result.returned.?, third.result.returned.?));

    // The result survives the caller's slice.
    const owned = try testing.allocator.dupe(SiteKey, &shuffled);
    const owned_callables = try testing.allocator.dupe(NodeIndex, &.{ 7, 3 });
    const kept = try analyzeSource(source, "f", &.{.{ .origins = owned, .callables = owned_callables }});
    defer kept.deinit();
    @memset(owned, .{ .kind = .headers, .node = 99, .context = 9 });
    @memset(owned_callables, 99);
    testing.allocator.free(owned);
    testing.allocator.free(owned_callables);
    try testing.expect(valueEql(first.result.returned.?, kept.result.returned.?));
}

test "state equality ignores insertion order and tells bottom from a reachable state" {
    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    var x: State = .{};
    try x.env.put(arena, 1, Value.clean);
    try x.env.put(arena, 2, secret_value);
    var y: State = .{};
    try y.env.put(arena, 2, secret_value);
    try y.env.put(arena, 1, Value.clean);
    try testing.expect(stateEql(x, y));

    try y.env.put(arena, 2, Value.clean);
    try testing.expect(!stateEql(x, y));

    const site: SiteKey = .{ .kind = .literal, .node = 5, .context = 0 };
    var with_summary: State = .{};
    try with_summary.heap.put(arena, site, .{ .summary = Value.clean });
    var without_summary: State = .{};
    try without_summary.heap.put(arena, site, .{});
    try testing.expect(!stateEql(with_summary, without_summary));
    try testing.expect(stateEql(with_summary, with_summary));

    try testing.expect(stateEql(State.bottom, State.bottom));
    try testing.expect(!stateEql(State.bottom, State{}));
}

// --- calls and captures (P4) ---
//
// These sources are internal evaluator fixtures. `s` is seeded secret and any
// other parameter clean, unless a test says otherwise. Each test has a clean
// contrast in which a literal replaces the secret.

const c_secret = [_]Value{ Value.clean, secret_value };

// An arrow function is legal only as a direct call argument. `id` returns the
// closure it receives, so a binding holds a closure. `thunk` calls it at once.
const id_fn = "function id(g) { return g; } ";
const thunk_fn = "function thunk(g) { return g(); } ";

test "a local call returns the callee's value" {
    try expectSecret("function id(x) { return x; } function f(s) { return id(s); }", &.{secret_value}, true);
    try expectSecret("function id(x) { return x; } function f(s) { return id(\"c\"); }", &.{secret_value}, false);
}

test "nested call sites keep allocated results distinct" {
    try expectSecret(
        "function make(x) { return [x]; } function pass(x) { return x; } function f(s) { const a = pass(make(\"c\")); const b = pass(make(s)); b[0] = s; return a[0]; }",
        &.{secret_value},
        false,
    );
}

test "typed branch join retains an env source" {
    try expectTypedFlowReport(
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  const value = env("FIXTURE_JOIN");
        \\  if (value === undefined) { return Response.text("absent"); }
        \\  let output = "public";
        \\  if (req.method === "POST") { output = value; }
        \\  return Response.text(output);
        \\}
    , &.{}, .{ .no_secret_leakage = false }, .{
        .kind = .secret_in_response,
        .code = "ZTS400",
        .message = "secret data flows into response body or header",
        .line = 7,
        .column = 23,
    });
}

test "a call joins every return of the callee" {
    try expectSecret(
        "function g(d, t) { if (d) { return \"c\"; } return t; } function f(c, s) { return g(c, s); }",
        &c_secret,
        true,
    );
    try expectSecret(
        "function g(d) { if (d) { return \"c\"; } return \"d\"; } function f(c, s) { return g(c); }",
        &c_secret,
        false,
    );
    // The first return alone would be clean, and so would the last alone.
    try expectSecret(
        "function g(d, t) { if (d) { return t; } return \"c\"; } function f(c, s) { return g(c, s); }",
        &c_secret,
        true,
    );
}

test "a callee's write through its argument reaches the caller's object" {
    try expectSecret(
        "function w(t, u) { t.x = u; return 0; } function f(s) { const o = { x: \"c\" }; w(o, s); return o.x; }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function w(t) { t.x = \"d\"; return 0; } function f(s) { const o = { x: \"c\" }; w(o); return o.x; }",
        &.{secret_value},
        false,
    );
}

test "a callee that never returns leaves no returned value and an unreachable exit" {
    const r = try analyzeSource(
        "function spin() { return spin(); } function f(s) { spin(); return s; }",
        "f",
        &.{secret_value},
    );
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expect(r.result.returned == null);
    try testing.expect(!r.result.exit.reachable);
    try testing.expectEqual(@as(usize, 0), r.result.completions.len);

    // The contrast: a callee that returns lets the caller go on.
    try expectSecret("function spin() { return 1; } function f(s) { spin(); return s; }", &.{secret_value}, true);

    // A `return` whose own expression holds the call returns nothing either.
    const inline_call = try analyzeSource(
        "function spin() { return spin(); } function f(s) { return spin() + s; }",
        "f",
        &.{secret_value},
    );
    defer inline_call.deinit();
    try testing.expect(!inline_call.result.cleared);
    try testing.expect(inline_call.result.returned == null);
    try testing.expectEqual(@as(usize, 0), inline_call.result.completions.len);
}

test "a callee that falls off its end returns to the caller" {
    try expectSecret(
        "function w(t, u) { t.x = u; } function f(s) { const o = { x: \"c\" }; w(o, s); return o.x; }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function w(t) { t.x = \"d\"; } function f(s) { const o = { x: \"c\" }; w(o); return o.x; }",
        &.{secret_value},
        false,
    );
}

test "a bare helper assert returns clean undefined to the caller" {
    try expectSecret("import { assert } from \"zttp:core\"; function g(d, t) { assert(d); return t; } function f(c, s) { return g(c, s); }", &c_secret, true);
    try expectSecret("import { assert } from \"zttp:core\"; function g(d) { assert(d); return \"c\"; } function f(c, s) { return g(c); }", &c_secret, false);
}

test "a callable set runs every function in both node orders" {
    try expectSecret(
        "function a(x) { return \"c\"; } function b(x) { return x; } function f(c, s) { return (c ? a : b)(s); }",
        &c_secret,
        true,
    );
    try expectSecret(
        "function b(x) { return x; } function a(x) { return \"c\"; } function f(c, s) { return (c ? a : b)(s); }",
        &c_secret,
        true,
    );
    try expectSecret(
        "function a(x) { return \"c\"; } function b(x) { return \"d\"; } function f(c, s) { return (c ? a : b)(s); }",
        &c_secret,
        false,
    );
}

test "a capture written after the closure is read through the cell" {
    try expectSecret(id_fn ++ "function f(s) { let r = \"c\"; const g = id(() => r); r = s; return g(); }", &.{secret_value}, true);
    try expectSecret(id_fn ++ "function f(s) { let r = \"c\"; const g = id(() => r); r = \"d\"; return g(); }", &.{secret_value}, false);
}

test "two activations of a captured const share one weak cell" {
    try expectSecret(
        id_fn ++ "function mk(v) { const x = v; return id(() => x); } function f(s) { const a = mk(s); const b = mk(\"c\"); return a(); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        id_fn ++ "function mk(v) { const x = v; return id(() => x); } function f(s) { const a = mk(\"d\"); const b = mk(\"c\"); return a(); }",
        &.{secret_value},
        false,
    );
}

test "two activations of a captured parameter share one weak cell" {
    try expectSecret(
        id_fn ++ "function mk(v) { return id(() => v); } function f(s) { const a = mk(s); mk(\"c\"); return a(); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        id_fn ++ "function mk(v) { return id(() => v); } function f(s) { const a = mk(\"d\"); mk(\"c\"); return a(); }",
        &.{secret_value},
        false,
    );
}

test "a captured match binding lives in its cell" {
    try expectSecret(
        "import { match } from \"zttp:core\"; " ++ thunk_fn ++ "function f(s) { const o = { text: s }; return match(o).with({}, (selected) => { const text = selected.text; return thunk(() => text); }).otherwise(() => \"c\"); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "import { match } from \"zttp:core\"; " ++ thunk_fn ++ "function f(s) { const o = { text: \"d\" }; return match(o).with({}, (selected) => { const text = selected.text; return thunk(() => text); }).otherwise(() => \"c\"); }",
        &.{secret_value},
        false,
    );
}

test "a capture follows the parser's binding, not the name" {
    // A declaration in a sibling block is a separate binding of `x`. The
    // closure reads the binding of its own block, so a secret written to the
    // other one never reaches it. A scan by name would join the two.
    try expectSecret(
        thunk_fn ++ "function f(c, s) { let r = \"c\"; if (c) { let x = s; } if (c) { let x = \"c\"; r = thunk(() => x); } return r; }",
        &c_secret,
        false,
    );
    try expectSecret(
        thunk_fn ++ "function f(c, s) { let r = \"c\"; if (c) { let x = s; r = thunk(() => x); } if (c) { let x = \"c\"; } return r; }",
        &c_secret,
        true,
    );
}

test "a module-level function resolves only when it is the single fixed declaration" {
    const definition = "function help(x) { return x; } ";
    try expectSecret(definition ++ "function f(s) { return help(s); }", &.{secret_value}, true);
    try expectSecret(definition ++ "function f(s) { return help(\"c\"); }", &.{secret_value}, false);
    // A forward read is an undeclared global when it is parsed.
    try expectSecret("function f(s) { return help(s); } " ++ definition, &.{secret_value}, true);
    try expectSecret("export function help(x) { return x; } function f(s) { return help(s); }", &.{secret_value}, true);

    // An assignment in another function may replace it.
    const assigned = try analyzeSource(
        definition ++ "function g() { help = g; return 0; } function f(s) { return help(s); }",
        "f",
        &.{secret_value},
    );
    defer assigned.deinit();
    try expectUnresolved(assigned.result, .identifier, .module_state_unmodeled);
}

test "a recursive call feeds its arguments into the entry" {
    const source = "function r(n, acc, t) { if (n) { return acc; } return r(true, t, t); } function f(s) { return r(false, \"c\", s); }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(
        "function r(n, acc) { if (n) { return acc; } return r(true, \"d\"); } function f(s) { return r(false, \"c\"); }",
        &.{secret_value},
        false,
    );
    // The entry keeps the first call's input: a recursive call that passes a
    // clean value does not replace the secret the first call passed.
    try expectSecret(
        "function r(n, acc) { if (n) { return acc; } return r(true, \"c\"); } function f(s) { return r(false, s); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function r(n, acc) { if (n) { return acc; } return r(true, \"c\"); } function f(s) { return r(false, \"d\"); }",
        &.{secret_value},
        false,
    );
    // The same when the result of the recursive call is not returned, so the
    // earlier summary cannot carry the first call's input to the last pass.
    try expectSecret(
        "function r(n, acc) { if (n) { return acc; } r(true, \"c\"); return acc; } function f(s) { return r(false, s); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function r(n, acc) { if (n) { return acc; } r(true, \"c\"); return acc; } function f(s) { return r(false, \"d\"); }",
        &.{secret_value},
        false,
    );
}

// The write sits in the branch that the recursive call does not take, so only
// the summary's heap shows it after the call. Three places hold the written
// value: a seeded unnamed origin, a local object, and a captured binding.
test "a recursive call returns the summary's write through a seeded parameter" {
    const origins_top: Value = .{ .origins_top = true };
    try expectSecret(
        "function r(q, n, x, y) { if (n) { q.out = x; return 0; } r(q, true, y, y); return q.out; } function f(p, s) { return r(p, false, \"c\", s); }",
        &.{ origins_top, secret_value },
        true,
    );
    try expectSecret(
        "function r(q, n, x, y) { if (n) { q.out = x; return 0; } r(q, true, y, y); return q.out; } function f(p, s) { return r(p, false, \"c\", \"d\"); }",
        &.{ origins_top, secret_value },
        false,
    );
}

test "a recursive call returns the summary's write through a local object" {
    try expectSecret(
        "function r(p, n, x, y) { if (n) { p.out = x; return 0; } r(p, true, y, y); return p.out; } function f(s) { const o = { out: \"c\" }; return r(o, false, \"c\", s); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function r(p, n, x, y) { if (n) { p.out = x; return 0; } r(p, true, y, y); return p.out; } function f(s) { const o = { out: \"c\" }; return r(o, false, \"c\", \"d\"); }",
        &.{secret_value},
        false,
    );
}

test "mutual recursion through a captured binding converges" {
    try expectSecret(
        id_fn ++ "function f(s) { let b = undefined; const a = id((n, x) => { if (n) { return x; } return b(true, s); }); b = id((n, x) => a(n, x)); return a(false, \"c\"); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        id_fn ++ "function f(s) { let b = undefined; const a = id((n, x) => { if (n) { return x; } return b(true, \"d\"); }); b = id((n, x) => a(n, x)); return a(false, \"c\"); }",
        &.{secret_value},
        false,
    );
}

test "recursion through a callable set converges" {
    try expectSecret(
        id_fn ++ "function f(c, s) { let g = id((n, x) => \"c\"); const a = id((n, x) => { if (n) { return x; } return g(true, s); }); g = c ? a : g; return g(false, \"c\"); }",
        &c_secret,
        true,
    );
    try expectSecret(
        id_fn ++ "function f(c, s) { let g = id((n, x) => \"c\"); const a = id((n, x) => { if (n) { return x; } return g(true, \"d\"); }); g = c ? a : g; return g(false, \"c\"); }",
        &c_secret,
        false,
    );
}

test "recursion inside a loop with break and continue after it" {
    try expectSecret(
        "function r(n, x, t) { if (n) { return x; } return r(true, t, t); } function f(s) { let out = \"c\"; for (const v of [false, true]) { out = r(false, \"c\", s); if (v) { break; } continue; } return out; }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function r(n, x) { if (n) { return x; } return r(true, \"d\"); } function f(s) { let out = \"c\"; for (const v of [false, true]) { out = r(false, \"c\"); if (v) { break; } continue; } return out; }",
        &.{secret_value},
        false,
    );
}

test "a labelled callee labels the call's value" {
    const retC = "function retC() { return \"c\"; } ";
    try expectSecret(retC ++ "function f(s) { const g = s || retC; return g(); }", &.{secret_value}, true);
    try expectSecret(retC ++ "function f(s) { const g = \"d\" || retC; return g(); }", &.{secret_value}, false);
}

test "a known callable joined with an unknown one is an unknown callee" {
    const source = "function retC() { return \"c\"; } function f(c, g) { const h = c ? retC : g; return h(); }";
    const unknown = try analyzeSource(source, "f", &.{ Value.clean, Value.top });
    defer unknown.deinit();
    try expectUnresolved(unknown.result, .call, .unknown_callee);

    // The contrast: the same join with a known function resolves.
    try expectSecret(
        "function retC() { return \"c\"; } function retD() { return \"d\"; } function f(c, g) { const h = c ? retC : retD; return h(); }",
        &.{ Value.clean, Value.clean },
        false,
    );
}

test "a call through a property dispatches to the stored function or the builtin" {
    // A callback method of an array resolves.
    const stored = "function retC() { return \"c\"; } ";
    try expectSecret(stored ++ "function f(s) { const a = [retC]; return a.map(() => s)[0]; }", &.{secret_value}, true);
    try expectSecret(stored ++ "function f(s) { const a = [retC]; return a.map(() => \"c\")[0]; }", &.{secret_value}, false);

    // The method of a native Result with the same name has no rule.
    const result_method = try analyzeSource(
        "function f(s) { return JSON.parse(s).map(() => \"c\")[0]; }",
        "f",
        &.{secret_value},
    );
    defer result_method.deinit();
    try expectUnresolved(result_method.result, .call, .no_operation_rule);

    // A function stored in a property runs, by name and by literal key.
    try expectSecret(stored ++ "function f(s) { const o = { m: retC }; return o.m(); }", &.{secret_value}, false);
    try expectSecret(stored ++ "function f(s) { const o = { m: retC }; return o[\"m\"](); }", &.{secret_value}, false);

    // The contrast: the same function called through a name resolves.
    try expectSecret(stored ++ "function f(s) { return retC(); }", &.{secret_value}, false);
}

test "a method read into a variable is an unknown callee" {
    const extracted = try analyzeSource(
        "function retC() { return \"c\"; } function f(c, s) { const x = c ? { slice: retC } : s; const g = x.slice; return g(); }",
        "f",
        &c_secret,
    );
    defer extracted.deinit();
    try expectUnresolved(extracted.result, .call, .unknown_callee);

    // The contrast: a function held in a variable resolves.
    try expectSecret(
        "function retC() { return \"c\"; } function retD() { return \"d\"; } function f(c, s) { const x = c ? retC : retD; const g = x; return g(); }",
        &c_secret,
        false,
    );
}

test "a call with no callable has no operation rule" {
    const empty = try analyzeSource("function f(x) { return x(1); }", "f", &.{Value.clean});
    defer empty.deinit();
    try expectUnresolved(empty.result, .call, .no_operation_rule);

    try expectSecret("function id(y) { return y; } function f(x) { return id(1); }", &.{Value.clean}, false);
}

test "call-site spread is refused by the strict checker" {
    const spread = try analyzeSource("function f(g, xs) { return g(...xs); }", "f", &.{ Value.clean, Value.clean });
    defer spread.deinit();
    try expectUnresolved(spread.result, .spread, .refused_by_strict);

    // The same call with a local callee is refused too, and a plain argument
    // to that callee is not.
    const local = try analyzeSource(
        "function id(y) { return y; } function f(xs) { return id(...xs); }",
        "f",
        &.{Value.clean},
    );
    defer local.deinit();
    try expectUnresolved(local.result, .spread, .refused_by_strict);
    try expectSecret("function id(y) { return y; } function f(xs) { return id(xs); }", &.{Value.clean}, false);

    const later = try analyzeSource(
        "function g(a, b) { return 0; } function store(t, v) { t.v = v; return \"c\"; } function f(s) { const x = { v: \"c\" }; g(...[], store(x, s)); return x.v; }",
        "f",
        &.{secret_value},
    );
    defer later.deinit();
    try expectUnresolved(later.result, .spread, .refused_by_strict);
    try testing.expect(later.returnedLabels().secret);

    const optional = try analyzeSource(
        "function retC() { return \"c\"; } function store(t, v) { t.v = v; return \"c\"; } function f(s) { const x = { v: \"c\" }; const o = { slice: retC }; o?.slice(...[], store(x, s)); return x.v; }",
        "f",
        &.{secret_value},
    );
    defer optional.deinit();
    try expectUnresolved(optional.result, .spread, .refused_by_strict);
    try testing.expect(optional.returnedLabels().secret);
}

test "the step budget is per root and fails closed" {
    const source = "function id(x) { return x; } function f(s) { let r = \"c\"; for (const v of [s, s]) { r = id(v); r = id(r); } return r; } function g(s) { return id(s); }";
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();

    const whole = try h.analyze("f", &.{secret_value});
    try testing.expect(!whole.cleared);
    try testing.expect(whole.returned.?.labels.secret);
    const needed = h.interp.steps;
    try testing.expect(needed > 0);

    h.interp.max_steps = needed - 1;
    const starved = try h.analyze("f", &.{secret_value});
    try testing.expect(starved.cleared);
    var budget_entries: usize = 0;
    for (starved.unresolved) |entry| {
        if (entry.owner == .budget_limit) budget_entries += 1;
    }
    try testing.expectEqual(@as(usize, 1), budget_entries);
    try testing.expect(starved.returned.?.labels.unknown);
    try testing.expectEqual(@as(usize, 0), starved.completions.len);

    // The counter restarts with the next root, and the smaller root fits.
    const small = try h.analyze("g", &.{secret_value});
    try testing.expect(!small.cleared);
    try testing.expect(valueEql(small.returned.?, secret_value));
    try testing.expect(h.interp.steps < needed - 1);

    // The limit itself is enough.
    h.interp.max_steps = needed;
    const exact = try h.analyze("f", &.{secret_value});
    try testing.expect(!exact.cleared);
}

test "calls that double at every level exhaust the default budget and fail closed" {
    const levels = 24;
    const source = comptime blk: {
        var text: []const u8 = "function g0(x) { return x; } ";
        for (1..levels) |i| {
            text = text ++ std.fmt.comptimePrint("function g{d}(x) {{ return g{d}(x) + g{d}(x); }} ", .{ i, i - 1, i - 1 });
        }
        break :blk text ++ std.fmt.comptimePrint("function f(s) {{ return g{d}(s); }}", .{levels - 1});
    };
    const r = try analyzeSource(source, "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(r.result.cleared);
    try testing.expect(r.harness.interp.steps > default_max_steps);
    var budget_entries: usize = 0;
    for (r.result.unresolved) |entry| {
        if (entry.owner == .budget_limit) budget_entries += 1;
    }
    try testing.expectEqual(@as(usize, 1), budget_entries);
}

/// `f` returns `g{n-1}(s)`, and each `g{i}` returns `g{i-1}(x)`, down to `g0`.
fn callChainSource(allocator: std.mem.Allocator, n: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll("function g0(x) { return x; }\n");
    for (1..n) |i| try aw.writer.print("function g{d}(x) {{ return g{d}(x); }}\n", .{ i, i - 1 });
    try aw.writer.print("function f(s) {{ return g{d}(s); }}\n", .{n - 1});
    return aw.toOwnedSlice();
}

test "a call chain past the activation limit records budget_limit" {
    const source = try callChainSource(testing.allocator, 2000);
    defer testing.allocator.free(source);
    const r = try analyzeSource(source, "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(r.result.cleared);
    var budget_entries: usize = 0;
    for (r.result.unresolved) |entry| {
        if (entry.owner == .budget_limit) budget_entries += 1;
    }
    try testing.expectEqual(@as(usize, 1), budget_entries);
}

test "a 32-function call chain keeps its verdict" {
    const source = try callChainSource(testing.allocator, 32);
    defer testing.allocator.free(source);
    const r = try analyzeSource(source, "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expect(r.returnedLabels().secret);
}

test "activation depth accepts 64 frames and refuses 65" {
    const accepted_source = try callChainSource(testing.allocator, 64);
    defer testing.allocator.free(accepted_source);
    const accepted = try analyzeSource(accepted_source, "f", &.{secret_value});
    defer accepted.deinit();
    try testing.expect(!accepted.result.cleared);
    try testing.expect(accepted.returnedLabels().secret);

    const refused_source = try callChainSource(testing.allocator, 65);
    defer testing.allocator.free(refused_source);
    const refused = try analyzeSource(refused_source, "f", &.{secret_value});
    defer refused.deinit();
    try testing.expect(refused.result.cleared);
    try expectUnresolved(refused.result, .function_expr, .budget_limit);
}

test "nested call sites in a call chain evaluate without native recursion" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try aw.writer.writeAll("function g0(x) { return x; }\n");
    for (1..60) |i| {
        try aw.writer.print("function g{d}(x) {{ return ", .{i});
        for (0..400) |_| try aw.writer.writeAll("[");
        try aw.writer.print("g{d}(x)", .{i - 1});
        for (0..400) |_| try aw.writer.writeAll("][0]");
        try aw.writer.writeAll("; }\n");
    }
    try aw.writer.writeAll("function f(s) { return g59(s); }\n");
    const r = try analyzeSource(aw.written(), "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(@as(usize, 0), r.result.unresolved.len);
    try testing.expect(r.returnedLabels().secret);
}

test "the recursion cap clears the result and convergence beats the cap" {
    const source = "function r(n, acc, t) { if (n) { return acc; } return r(true, t, t); } function f(s) { return r(false, \"c\", s); }";
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    const roomy = try h.analyze("f", &.{secret_value});
    try testing.expect(!roomy.cleared);
    try testing.expect(roomy.returned.?.labels.secret);
    const passes = h.interp.recursion_passes_peak;
    try testing.expect(passes >= 2);

    const capped = try Harness.create(testing.allocator, source);
    defer capped.destroy();
    capped.interp.max_recursion_passes = 1;
    try expectUnresolved(try capped.analyze("f", &.{secret_value}), .function_expr, .fixpoint_limit);

    // A cap below 1 is treated as 1.
    const zero = try Harness.create(testing.allocator, source);
    defer zero.destroy();
    zero.interp.max_recursion_passes = 0;
    try expectUnresolved(try zero.analyze("f", &.{secret_value}), .function_expr, .fixpoint_limit);

    const short = try Harness.create(testing.allocator, source);
    defer short.destroy();
    short.interp.max_recursion_passes = passes - 1;
    try expectUnresolved(try short.analyze("f", &.{secret_value}), .function_expr, .fixpoint_limit);

    // Convergence on the last permitted pass is convergence.
    const exact = try Harness.create(testing.allocator, source);
    defer exact.destroy();
    exact.interp.max_recursion_passes = passes;
    const converged = try exact.analyze("f", &.{secret_value});
    try testing.expect(!converged.cleared);
    try testing.expect(converged.returned.?.labels.secret);
}

test "a capture cell is not an object and a read through an unnamed origin skips it" {
    // `p` stands for any object. The captured `r` holds the secret, and a
    // read of `p.x` must not see it: no value points at a capture cell.
    const origins_top: Value = .{ .origins_top = true };
    try expectSecret(
        id_fn ++ "function f(p, s) { let r = s; const g = id(() => r); return p.x; }",
        &.{ origins_top, secret_value },
        false,
    );
    try expectSecret(
        id_fn ++ "function f(p, s) { let r = s; const g = id(() => r); return g(); }",
        &.{ origins_top, secret_value },
        true,
    );
}

// --- builtin globals and operations (P5a) ---
//
// These sources are internal evaluator fixtures. `s` is seeded secret. Each
// secret test has a contrast in which a literal replaces the secret, so the
// result is clean. Test 25 of the P5 specification is test 51, in the P5c
// section: `map` is the only name that `Array.prototype` and
// `Result.prototype` share.

/// Run `f` and require a result whose `returned` carries exactly the labels in
/// `expected`, with the result resolved.
fn expectLabels(source: []const u8, params: []const Value, expected: LabelSet) !void {
    const r = try analyzeSource(source, "f", params);
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(@as(u16, @bitCast(expected)), @as(u16, @bitCast(r.returnedLabels())));
}

/// `expectLabels` with the policy's `env.public` names set on the evaluator.
fn expectLabelsPublic(source: []const u8, env_public: []const []const u8, expected: LabelSet) !void {
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    h.interp.env_public = env_public;
    const result = try h.analyze("f", &.{Value.clean});
    try testing.expect(!result.cleared);
    const labels = (result.returned orelse return error.TestUnexpectedResult).labels;
    try testing.expectEqual(@as(u16, @bitCast(expected)), @as(u16, @bitCast(labels)));
}

// P5 specification test 1.
test "a user method runs through a property call" {
    const helpers = "function ident(x) { return x; } function retC(x) { return \"c\"; } ";
    try expectSecret(helpers ++ "function f(s) { const o = { m: ident }; return o.m(s); }", &.{secret_value}, true);
    try expectSecret(helpers ++ "function f(s) { const o = { m: retC }; return o.m(s); }", &.{secret_value}, false);
}

// P5 specification test 2.
test "the string candidate runs beside a user method" {
    const retC = "function retC(x) { return \"c\"; } ";
    try expectSecret(retC ++ "function f(s) { const o = { slice: retC }; return o.slice(s); }", &.{secret_value}, true);
    try expectSecret(retC ++ "function f(s) { const o = { slice: retC }; return o.slice(\"d\"); }", &.{secret_value}, false);
}

// P5 specification test 3.
test "a string method carries its receiver and its arguments" {
    try expectSecret("function f(s) { return \"a\".concat(s); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return \"a\".concat(\"b\"); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return s.slice(1); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return s.slice(1); }", &.{Value.clean}, false);
}

// P5 specification test 4.
test "split makes an array of labelled pieces" {
    try expectSecret("function f(s) { const p = s.split(\",\"); return p[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { const p = \"a,b\".split(\",\"); return p[0]; }", &.{secret_value}, false);
}

// P5 specification test 5.
test "push writes its argument into the receiver" {
    try expectSecret("function f(s) { const xs = []; xs.push(s); return xs[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { const xs = []; xs.push(\"c\"); return xs[0]; }", &.{secret_value}, false);
}

// P5 specification test 8.
test "join, indexOf, and includes read the elements of the receiver" {
    try expectSecret("function f(s) { return [s].join(\",\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [s].indexOf(\"x\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [s].includes(\"x\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].join(\",\"); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return [\"c\"].indexOf(\"x\"); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return [\"c\"].includes(\"x\"); }", &.{secret_value}, false);
    // The same with the element in a named cell.
    try expectSecret("function f(s) { const a = []; a[\"0\"] = s; return a.join(\",\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { const a = []; a[\"0\"] = s; return a.indexOf(\"x\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { const a = []; a[\"0\"] = \"c\"; return a.join(\",\"); }", &.{secret_value}, false);
}

// P5 specification test 10.
test "JSON and a nested container carry their labels and keep a location" {
    try expectSecret("function f(s) { return JSON.stringify({ x: s }); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return JSON.stringify({ x: 1 }); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return JSON.parse(s).x; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return JSON.parse(\"{}\").x; }", &.{secret_value}, false);

    // The nested container has a location, so a write to it lands in the site.
    const nested = "function f(s) { const p = JSON.parse(\"[[1]]\"); const q = p[\"0\"]; q[\"0\"] = s; return p[\"0\"][\"0\"]; }";
    try expectSecret(nested, &.{secret_value}, true);
    const clean_nested = "function f(s) { const p = JSON.parse(\"[[1]]\"); const q = p[\"0\"]; q[\"0\"] = \"c\"; return p[\"0\"][\"0\"]; }";
    try expectSecret(clean_nested, &.{secret_value}, false);

    const inner = try analyzeSource("function f(s) { const p = JSON.parse(\"[[1]]\"); const q = p[\"0\"]; return q; }", "f", &.{secret_value});
    defer inner.deinit();
    const q = inner.result.returned.?;
    try testing.expect(q.origins.len > 0);
    try testing.expect(!q.origins_top);
}

// P5 specification test 11.
test "Object.keys, values, and entries carry what the object holds" {
    try expectSecret("function f(s) { const o = {}; o[s] = \"x\"; return Object.keys(o)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { const o = {}; o[\"k\"] = \"x\"; return Object.keys(o)[0]; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return Object.values({ x: s })[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return Object.values({ x: \"c\" })[0]; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return Object.entries({ x: s })[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return Object.entries({ x: \"c\" })[0]; }", &.{secret_value}, false);
}

// P5 specification test 12.
test "a spread of a native function keeps the implicit native value" {
    const r = try analyzeSource("function f(s) { const o = { ...Response }; const g = o.json; return g(); }", "f", &.{secret_value});
    defer r.deinit();
    try expectUnresolved(r.result, .call, .unknown_callee);

    // The contrast: a spread of a plain object has no native method.
    try expectSecret("function f(s) { const o = { ...{ a: \"c\" } }; return o.a; }", &.{secret_value}, false);
}

// P5 specification test 13.
test "a call on a receiver of unknown origin is an unknown callee" {
    const unnamed: Value = .{ .origins_top = true };
    const r = try analyzeSource("function f(p) { return p.foo(); }", "f", &.{unnamed});
    defer r.deinit();
    try expectUnresolved(r.result, .call, .unknown_callee);
}

// P5 specification test 14.
test "a call through a dynamic method key is an unknown callee" {
    const r = try analyzeSource("function f(o, k) { return o[k](); }", "f", &.{ Value.clean, Value.clean });
    defer r.deinit();
    try expectUnresolved(r.result, .call, .unknown_callee);

    // A numeric literal names no method either.
    const index = try analyzeSource("function f(o) { return o[0](); }", "f", &.{Value.clean});
    defer index.deinit();
    try expectUnresolved(index.result, .call, .unknown_callee);
}

// P5 specification test 16.
test "a write to a shared runtime object is a module-state write" {
    const math = try analyzeSource("function f(s) { Math.x = s; return 1; }", "f", &.{secret_value});
    defer math.deinit();
    try expectUnresolved(math.result, .assignment, .module_state_unmodeled);

    const alias = try analyzeSource("function f(s) { const g = parseInt; g.x = s; return 1; }", "f", &.{secret_value});
    defer alias.deinit();
    try expectUnresolved(alias.result, .assignment, .module_state_unmodeled);

    // The contrast: a write to a local object is resolved.
    try expectSecret("function f(s) { const o = {}; o.x = s; return 1; }", &.{secret_value}, false);
}

// P5 specification test 17.
test "an unknown global is refused by the strict checker" {
    const r = try analyzeSource("function f(s) { return foo; }", "f", &.{secret_value});
    defer r.deinit();
    try expectUnresolved(r.result, .identifier, .refused_by_strict);

    // A known global that no rule models has no operation rule.
    const request = try analyzeSource("function f(s) { return Request; }", "f", &.{secret_value});
    defer request.deinit();
    try expectUnresolved(request.result, .identifier, .no_operation_rule);
}

// P5 specification test 18.
test "hole never returns" {
    const r = try analyzeSource("function f(s) { return hole() + s; }", "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expect(r.result.returned == null);
    try testing.expectEqual(@as(usize, 0), r.result.completions.len);
    try testing.expect(!r.result.exit.reachable);

    // The contrast: an ordinary call lets the caller go on.
    try expectSecret("function f(s) { return parseInt(\"1\") + s; }", &.{secret_value}, true);
}

// P5 specification test 19.
test "clock and random reads carry nondeterministic" {
    const nondeterministic: LabelSet = .{ .nondeterministic = true };
    try expectLabels("function f(s) { return Math.random(); }", &.{secret_value}, nondeterministic);
    try expectLabels("function f(s) { return Date.now(); }", &.{secret_value}, nondeterministic);
    try expectLabels("function f(s) { return Math.pow(2, 3); }", &.{secret_value}, .empty);
}

// P5 specification test 20.
test "a Result method with a callback has no operation rule" {
    const sources = [_][]const u8{
        "function f(s) { return JSON.parse(s).map((x) => x); }",
        "function f(s) { return JSON.parse(s).mapErr((x) => x); }",
        "function f(s) { return JSON.parse(s).andThen((x) => x); }",
        "function f(s) { return JSON.parse(s).match((x) => x); }",
    };
    inline for (sources) |source| {
        const r = try analyzeSource(source, "f", &.{secret_value});
        defer r.deinit();
        try expectUnresolved(r.result, .call, .no_operation_rule);
    }

    // The contrast: a sort with no comparator has a rule.
    try expectSecret("function f(s) { return [s].toSorted()[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].toSorted()[0]; }", &.{secret_value}, false);
}

// P5 specification test 21.
test "a property read adds a native function only where the runtime may find one" {
    // An object literal's own field is not a method.
    const one = "function one() { return 1; } ";
    const own = try analyzeSource(one ++ "function f() { const o = { handler: one }; return o.handler; }", "f", &.{});
    defer own.deinit();
    try testing.expect(!own.result.returned.?.callables_top);
    try testing.expectEqual(@as(usize, 1), own.result.returned.?.callables.len);

    // A name that String.prototype holds may be a method of a joined value.
    const method = try analyzeSource(one ++ "function f() { const o = { handler: one }; return o.slice; }", "f", &.{});
    defer method.deinit();
    try testing.expect(method.result.returned.?.callables_top);

    // A stored callables_top survives a read of any name.
    const unknown_function: Value = .{ .callables_top = true };
    const stored = try analyzeSource("function f(g) { const o = { handler: g }; return o.handler; }", "f", &.{unknown_function});
    defer stored.deinit();
    try testing.expect(stored.result.returned.?.callables_top);

    // A name that no builtin holds, on a receiver that holds no native
    // method, reads nothing but the stored content.
    const other = try analyzeSource(one ++ "function f() { const o = { handler: one }; return o.other; }", "f", &.{});
    defer other.deinit();
    try testing.expect(!other.result.returned.?.callables_top);
    try testing.expectEqual(@as(usize, 0), other.result.returned.?.callables.len);

    // A key that is not a literal may name a method.
    const dynamic = try analyzeSource(one ++ "function f(k) { const o = { handler: one }; return o[k]; }", "f", &.{Value.clean});
    defer dynamic.deinit();
    try testing.expect(dynamic.result.returned.?.callables_top);

    // A numeric literal names no method.
    const indexed = try analyzeSource(one ++ "function f() { const o = [one]; return o[0]; }", "f", &.{});
    defer indexed.deinit();
    try testing.expect(!indexed.result.returned.?.callables_top);
}

// P5 specification test 22.
test "a user Math does not replace a call that compiles to an opcode" {
    const user_math = "function retC(x) { return \"c\"; } const Math = { floor: retC }; ";
    try expectSecret(user_math ++ "function f(s) { return Math.floor(s); }", &.{secret_value}, true);
    try expectSecret(user_math ++ "function f(s) { return Math.floor(\"d\"); }", &.{secret_value}, false);
    try expectSecret(user_math ++ "function f(s) { return Math.max(s, 1); }", &.{secret_value}, true);
}

// P5 specification test 23.
test "Response body methods preserve body provenance" {
    try expectSecret("function f(s) { return Response.json(s).text(); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return Response.json(\"public\").text(); }", &.{secret_value}, false);
    const tainted = try probe("function f(s) { return Response.json(s); }", &.{secret_value});
    try testing.expect(!tainted.cleared);
    try testing.expect(tainted.deep.labels.secret);
    const clean = try probe("function f(s) { return Response.json(\"c\"); }", &.{secret_value});
    try testing.expect(!clean.cleared);
    try testing.expect(!clean.deep.labels.secret);
}

test "reach sees the cells of a write through an unnamed target" {
    // `p` may be any object, so the write lands in `top_cell`. `o.inner` is
    // `p`, and serializing `o` reaches what was written through it.
    const unnamed: Value = .{ .origins_top = true };
    try expectSecret(
        "function f(p, s) { p.x = s; const o = { inner: p }; return JSON.stringify(o); }",
        &.{ unnamed, secret_value },
        true,
    );
    try expectSecret(
        "function f(p, s) { p.x = \"c\"; const o = { inner: p }; return JSON.stringify(o); }",
        &.{ unnamed, secret_value },
        false,
    );
}

// P5 specification test 24.
test "a call of a builtin namespace member stays resolved and clean" {
    try expectSecret("function f(s) { return JSON.stringify({ x: 1 }); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return Number.isInteger(1); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return String.fromCharCode(65); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return Array.isArray([s]); }", &.{secret_value}, true);
}

test "a builtin global function uses its row" {
    try expectSecret("function f(s) { return parseInt(s); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return parseInt(\"1\"); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return String(s); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return Number(\"1\"); }", &.{secret_value}, false);
    try expectSecret("function f(s) { return isDict(s); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return range(s)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return range(3)[0]; }", &.{secret_value}, false);
    try expectSecret("function f(s) { return requestJson(s)[\"x\"]; }", &.{secret_value}, true);

    // A module declaration of the same name replaces the builtin.
    const own = try analyzeSource("function parseInt(x) { return \"c\"; } function f(s) { return parseInt(s); }", "f", &.{secret_value});
    defer own.deinit();
    try testing.expect(!own.result.cleared);
    try testing.expect(own.returnedLabels().isEmpty());

    // Response is a function too: a direct call may reach any function.
    const response = try analyzeSource("function f(s) { return Response(s); }", "f", &.{secret_value});
    defer response.deinit();
    try expectUnresolved(response.result, .call, .unknown_callee);

    // A namespace that is not a function has no operation rule when called.
    const json = try analyzeSource("function f(s) { return JSON(s); }", "f", &.{secret_value});
    defer json.deinit();
    try expectUnresolved(json.result, .call, .no_operation_rule);
}

/// What `censusBuiltins` found: the known globals that exist, the callable
/// properties it enumerated, and the rows it matched.
const BuiltinCensus = struct { globals: usize, properties: usize, rows: usize };

const BuiltinCensusError = error{
    /// A callable global has neither a row nor a callable-namespace entry.
    GlobalWithoutRow,
    /// A global row names a global that is missing or not callable.
    RowWithoutGlobal,
    /// A callable property has no row.
    PropertyWithoutRow,
    /// A row names no callable property.
    RowWithoutProperty,
    /// A callable property has no name.
    UnnamedProperty,
    /// A `no_rule` row states no reason.
    RowWithoutReason,
};

/// Check `rows` against the builtins registered in `ctx`, in both directions.
fn censusBuiltins(ctx: *engine.context.Context, rows: []const OperationRow) (BuiltinCensusError || std.mem.Allocator.Error)!BuiltinCensus {
    const used = try testing.allocator.alloc(bool, rows.len);
    defer testing.allocator.free(used);
    @memset(used, false);
    var globals: usize = 0;
    var properties: usize = 0;

    // Globals: every callable known global is a global-function row or a
    // callable namespace, and every global row names a callable global.
    for (known_globals.names) |name| {
        const atom = try ctx.atoms.intern(name);
        const value = ctx.getGlobal(atom) orelse continue;
        globals += 1;
        if (!value.isCallable()) continue;
        const row_index = rowIndex(rows, "global", name);
        if (row_index == null and !containsString(&callable_namespaces, name)) return error.GlobalWithoutRow;
        if (row_index) |i| used[i] = true;
    }
    for (rows, used) |row, was_used| {
        if (std.mem.eql(u8, row.scope, "global") and !was_used) return error.RowWithoutGlobal;
    }

    // Properties: every callable own property of a namespace and of the three
    // prototypes has a row, and every row names one.
    const pool = ctx.hidden_class_pool orelse return error.PropertyWithoutRow;
    const prototypes = [_]struct { scope: []const u8, object: ?*object.JSObject }{
        .{ .scope = "Array.prototype", .object = ctx.array_prototype },
        .{ .scope = "String.prototype", .object = ctx.string_prototype },
        .{ .scope = "Result.prototype", .object = ctx.result_prototype },
    };
    for (prototypes) |prototype| {
        const holder = prototype.object orelse continue;
        properties += try censusProperties(ctx, pool, rows, used, prototype.scope, holder);
    }
    for (namespace_names) |name| {
        const value = ctx.getGlobal(try ctx.atoms.intern(name)) orelse continue;
        if (!value.isObject()) continue;
        properties += try censusProperties(ctx, pool, rows, used, name, value.toPtr(object.JSObject));
    }

    var matched: usize = 0;
    for (rows, used) |row, was_used| {
        if (!was_used) return error.RowWithoutProperty;
        if (row.rule == .no_rule and row.reason.len == 0) return error.RowWithoutReason;
        matched += 1;
    }
    return .{ .globals = globals, .properties = properties, .rows = matched };
}

fn rowIndex(rows: []const OperationRow, scope: []const u8, name: []const u8) ?usize {
    for (rows, 0..) |row, i| {
        if (std.mem.eql(u8, row.scope, scope) and std.mem.eql(u8, row.name, name)) return i;
    }
    return null;
}

/// The callable own properties of `holder`, each marked in `used`.
fn censusProperties(
    ctx: *engine.context.Context,
    pool: *const object.HiddenClassPool,
    rows: []const OperationRow,
    used: []bool,
    scope: []const u8,
    holder: *object.JSObject,
) (BuiltinCensusError || std.mem.Allocator.Error)!usize {
    var count: usize = 0;
    var it = holder.propertyIterator(pool);
    while (it.next()) |entry| {
        if (!entry.value.isCallable()) continue;
        count += 1;
        const name = ctx.atoms.getName(entry.atom) orelse return error.UnnamedProperty;
        const i = rowIndex(rows, scope, name) orelse return error.PropertyWithoutRow;
        used[i] = true;
    }
    return count;
}

// P5 specification test 26.
test "census C1: every registered builtin has a row and every row names a builtin" {
    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const allocator = arena_owner.allocator();
    const ctx = try engine.context.Context.init(allocator, .{});
    defer ctx.deinit();
    try engine.builtins.initBuiltins(ctx);

    const counts = try censusBuiltins(ctx, &operation_rows);
    std.debug.print(
        "flow_interp builtin census: {d} known globals found, {d} callable properties, {d} rows\n",
        .{ counts.globals, counts.properties, counts.rows },
    );
    // A floor on the input: a census that enumerated nothing would pass.
    try testing.expect(counts.globals >= 18);
    // F5 removes console.log. The other callable properties remain.
    try testing.expectEqual(@as(usize, 74), counts.properties);
    try testing.expectEqual(operation_rows.len, counts.rows);
    // Every property belongs to one row, and a global function has a row of
    // its own, so the rows cover the properties and the global functions.
    try testing.expect(counts.rows >= counts.properties);

    // A probe that removes one row must fail. `String` and `Number` are also
    // callable namespaces, so removing their global row leaves a census that
    // still holds; every other row is tested.
    for (operation_rows, 0..) |row, skipped| {
        const global_namespace = std.mem.eql(u8, row.scope, "global") and containsString(&callable_namespaces, row.name);
        if (global_namespace) continue;
        const without = try allocator.alloc(OperationRow, operation_rows.len - 1);
        @memcpy(without[0..skipped], operation_rows[0..skipped]);
        @memcpy(without[skipped..], operation_rows[skipped + 1 ..]);
        // A global function without a row is a callable global with no row.
        const expected = if (std.mem.eql(u8, row.scope, "global")) error.GlobalWithoutRow else error.PropertyWithoutRow;
        try testing.expectError(expected, censusBuiltins(ctx, without));
    }

    // A row that names nothing registered fails the other direction.
    const extra = try allocator.alloc(OperationRow, operation_rows.len + 1);
    @memcpy(extra[0..operation_rows.len], &operation_rows);
    extra[operation_rows.len] = .{ .scope = "Math", .name = "noSuchMember", .rule = .deep_scalar, .defense = .keep };
    try testing.expectError(error.RowWithoutProperty, censusBuiltins(ctx, extra));

    // A global row for a name that is not a global fails too.
    extra[operation_rows.len] = .{ .scope = "global", .name = "noSuchGlobal", .rule = .deep_scalar, .defense = .keep };
    try testing.expectError(error.RowWithoutGlobal, censusBuiltins(ctx, extra));

    // A row with no rule states its reason.
    const silent = try allocator.dupe(OperationRow, &operation_rows);
    for (silent) |*row| {
        if (row.rule == .no_rule) row.reason = "";
    }
    try testing.expectError(error.RowWithoutReason, censusBuiltins(ctx, silent));

    // After P5c the only rows with no rule are the methods of a native Result,
    // and the only rows with a callback reason are its four callback methods.
    var without_rule: usize = 0;
    var callback_rows: usize = 0;
    for (operation_rows) |row| {
        if (row.rule == .no_rule) {
            without_rule += 1;
            try testing.expectEqualStrings("Result.prototype", row.scope);
        }
        if (std.mem.eql(u8, row.reason, callback_reason)) {
            callback_rows += 1;
            try testing.expectEqualStrings("Result.prototype", row.scope);
            try testing.expect(containsString(&.{ "map", "mapErr", "andThen", "match" }, row.name));
        }
    }
    try testing.expectEqual(@as(usize, 9), without_rule);
    try testing.expectEqual(@as(usize, 4), callback_rows);
}

// --- P5b: the calls of virtual-module exports ---

const user_input_value = Value.labelled(.{ .user_input = true });

/// Run `f` and require a resolved result whose returned `secret` flag is
/// `expected`. Other labels may be present.
fn expectSecretBit(source: []const u8, params: []const Value, expected: bool) !void {
    const r = try analyzeSource(source, "f", params);
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(expected, r.returnedLabels().secret);
}

// P5 specification test 27.
test "an identity export carries the secret of its argument" {
    const text = "import { unescapeHtml } from \"zttp:text\"; ";
    try expectSecret(text ++ "function f(s) { return unescapeHtml(s); }", &.{secret_value}, true);
    try expectSecret(text ++ "function f(s) { return unescapeHtml(\"c\"); }", &.{secret_value}, false);

    // The local name may differ from the exported one.
    const alias = "import { unescapeHtml as plain } from \"zttp:text\"; ";
    try expectSecret(alias ++ "function f(s) { return plain(s); }", &.{secret_value}, true);

    // A local binding of the same name is refused: no scope may shadow an import.
    try expectShadowRefused(text ++ "function f(s) { const unescapeHtml = (x) => \"c\"; return unescapeHtml(s); }");
}

// P5 specification test 28.
test "an export that answers a fact about its argument carries a nested secret" {
    const collections = "import { dictHas } from \"zttp:collections\"; ";
    try expectSecret(collections ++ "function f(s) { return dictHas({ x: s }, \"x\"); }", &.{secret_value}, true);
    try expectSecret(collections ++ "function f(s) { return dictHas({ x: \"c\" }, \"x\"); }", &.{secret_value}, false);
}

// P5 specification test 29.
test "mask declassifies under a literal bound and an argument that holds no object" {
    const text = "import { mask } from \"zttp:text\"; ";
    // The parameter stands for an unmodified source value, as an `env()` read does.
    var exact_secret = secret_value;
    exact_secret.source_exact = true;
    inline for (.{
        "function f(s) { return mask(s, 4); }",
        "function f(s) { return String(mask(s, 4)); }",
        "function f(s) { return mask(s, 0); }",
    }) |body| {
        const r = try analyzeSource(text ++ body, "f", &.{exact_secret});
        defer r.deinit();
        try testing.expect(!r.result.cleared);
        try testing.expect(!r.returnedLabels().secret);
        try testing.expect(r.returnedLabels().internal);
    }

    // A bound that is not a literal keeps the secret, and so does an
    // argument that holds an object, whose cells a declassified summary
    // would drop.
    try expectSecretBit(text ++ "function f(s, n) { return mask(s, n); }", &.{ secret_value, Value.clean }, true);
    try expectSecretBit(text ++ "function f(s, n) { return String(mask(s, n)); }", &.{ secret_value, Value.clean }, true);
    try expectSecretBit(text ++ "function f(s) { return mask({ x: s }, 4); }", &.{secret_value}, true);

    // An omitted, too large, float, or negative bound keeps the secret, and so
    // does a secret that is not an unmodified source value (D-015).
    inline for (.{
        "function f(s) { return mask(s); }",
        "function f(s) { return mask(s, 5); }",
        "function f(s) { return mask(s, 4.0); }",
        "function f(s) { return mask(s, -1); }",
    }) |body| try expectSecretBit(text ++ body, &.{exact_secret}, true);
    try expectSecretBit(text ++ "function f(s) { return mask(s, 4); }", &.{secret_value}, true);
}

// P5 specification test 30, as rewritten by D-014.
test "typed env policy lists only the exact public name" {
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  const value = env("PORT");
        \\  if (value === undefined) { return Response.text("absent"); }
        \\  return Response.text(value);
        \\}
    ;
    try expectTypedFlowReport(source, &.{"PORT"}, .{}, null);
    try expectTypedFlowReport(source, &.{"port"}, .{ .no_secret_leakage = false }, .{
        .kind = .secret_in_response,
        .code = "ZTS400",
        .message = "secret data flows into response body or header",
        .line = 5,
        .column = 23,
        .witness = .env_present,
    });
}

test "env gives config only for a name the policy lists in env.public" {
    const env = "import { env } from \"zttp:env\"; ";
    const public_names = [_][]const u8{ "PORT", "api_key" };
    inline for (.{ "API_KEY", "db_password", "PORT", "APP_NAME" }) |literal| {
        const source = env ++ "function f() { return env(\"" ++ literal ++ "\"); }";
        // No policy: every literal name is secret, whatever its spelling.
        try expectLabels(source, &.{}, secret);
    }
    const listed = env ++ "function f() { return env(\"PORT\"); }";
    try expectLabelsPublic(listed, &public_names, .{ .config = true });
    // A name that is not listed stays secret, and the match is exact: the
    // listed `api_key` does not make `API_KEY` public.
    try expectLabelsPublic(env ++ "function f() { return env(\"APP_NAME\"); }", &public_names, secret);
    try expectLabelsPublic(env ++ "function f() { return env(\"API_KEY\"); }", &public_names, secret);
    // A name that is not a literal may be any variable, even when it holds a listed one.
    try expectLabelsPublic(env ++ "function f(n) { return env(n); }", &public_names, secret);
}

test "an env name bound to a const through links is public when the policy lists it" {
    const env = "import { env } from \"zttp:env\"; ";
    const public_names = [_][]const u8{"PORT"};
    try expectLabelsPublic(env ++ "function f() { const KEY = \"PORT\"; return env(KEY); }", &public_names, .{ .config = true });
    try expectLabelsPublic(env ++ "function f() { const A = \"PORT\"; const B = A; const C = B; return env(C); }", &public_names, .{ .config = true });
    // A const bound to a name that the policy does not list stays secret.
    try expectLabelsPublic(env ++ "function f() { const KEY = \"API_KEY\"; return env(KEY); }", &public_names, secret);
    // A parameter does not take the literal of a const of a sibling function.
    try expectLabelsPublic(env ++ "function a() { const K = \"PORT\"; return K; } function f(K) { return env(K); }", &public_names, secret);
    // A let, and a const that holds a call, are not literals.
    try expectLabelsPublic(env ++ "function f() { let K = \"PORT\"; return env(K); }", &public_names, secret);
    try expectLabelsPublic(env ++ "function name() { return \"PORT\"; } function f() { const K = name(); return env(K); }", &public_names, secret);
}

test "typed env policy lists the public name that a const holds" {
    const source =
        \\import { env } from "zttp:env";
        \\const KEY = "PORT";
        \\function handler(req: Request): Response {
        \\  const value = env(KEY);
        \\  if (value === undefined) { return Response.text("absent"); }
        \\  return Response.text(value);
        \\}
    ;
    try expectTypedFlowReport(source, &.{"PORT"}, .{}, null);
    try expectTypedFlowReport(source, &.{"OTHER"}, .{ .no_secret_leakage = false }, .{
        .kind = .secret_in_response,
        .code = "ZTS400",
        .message = "secret data flows into response body or header",
        .line = 6,
        .column = 23,
        .witness = .env_present,
    });
}

// P5 specification test 31.
test "an export result aliases the container passed to it" {
    const validate = "import { validateObject } from \"zttp:validate\"; ";
    const write = validate ++ "function f(s) { const o = { x: \"c\" }; const r = validateObject(\"n\", o); r.value.x = s; return o.x; }";
    try expectSecret(write, &.{secret_value}, true);
    const clean = validate ++ "function f(s) { const o = { x: \"c\" }; const r = validateObject(\"n\", o); r.value.x = \"c\"; return o.x; }";
    try expectSecret(clean, &.{secret_value}, false);
    const wrapper = validate ++ "function f(s) { const o = { x: \"c\" }; const r = validateObject(\"n\", o); r.x = s; return o.x; }";
    try expectSecret(wrapper, &.{secret_value}, false);
}

// P5 specification test 32.
test "an export hands back a function stored in its argument" {
    const collections = "import { dictEmpty, dictSet, dictGet } from \"zttp:collections\"; ";
    const stored = collections ++
        "function ident(x) { return x; } function f(s) { const h = dictGet(dictSet(dictEmpty(), \"k\", ident), \"k\"); return h(s); }";
    try expectSecret(stored, &.{secret_value}, true);
    const clean = collections ++
        "function retC(x) { return \"c\"; } function f(s) { const h = dictGet(dictSet(dictEmpty(), \"k\", retC), \"k\"); return h(s); }";
    try expectSecret(clean, &.{secret_value}, false);
}

// P5 specification test 33.
test "routerMatch returns a route handler that runs" {
    const router = "import { routerMatch } from \"zttp:router\"; ";
    const routed = router ++
        "function ident(x) { return x; } function f(s, req) { const routes = { \"GET /x\": ident }; const m = routerMatch(routes, req); const h = m.handler; return h(s); }";
    try expectSecretBit(routed, &.{ secret_value, Value.clean }, true);
    const clean = router ++
        "function retC(x) { return \"c\"; } function f(s, req) { const routes = { \"GET /x\": retC }; const m = routerMatch(routes, req); const h = m.handler; return h(s); }";
    try expectSecretBit(clean, &.{ secret_value, Value.clean }, false);
}

// P5 specification test 34.
test "a state reader carries unknown and a clock or random export is nondeterministic" {
    const cache = "import { cacheGet } from \"zttp:cache\"; ";
    const read = try analyzeSource(cache ++ "function f() { return cacheGet(\"ns\", \"k\"); }", "f", &.{});
    defer read.deinit();
    try testing.expect(!read.result.cleared);
    try testing.expect(read.returnedLabels().unknown);

    // The capability half: `uuid` declares a random source.
    const id = "import { uuid } from \"zttp:id\"; ";
    try expectLabels(id ++ "function f() { return uuid(); }", &.{}, .{ .internal = true, .nondeterministic = true });

    // The stateful half: `sqlOne` reads a stateful module and declares no
    // clock or random source.
    const sql = try analyzeSource("import { sqlOne } from \"zttp:sql\"; function f() { return sqlOne(\"q\"); }", "f", &.{});
    defer sql.deinit();
    try testing.expect(sql.returnedLabels().nondeterministic);
}

// P5 specification test 35.
test "a validating export keeps the user input it was given" {
    const validate = "import { validateObject } from \"zttp:validate\"; ";
    const checked = try analyzeSource(validate ++ "function f(u) { return validateObject(\"n\", u); }", "f", &.{user_input_value});
    defer checked.deinit();
    try testing.expect(!checked.result.cleared);
    const deep = try checked.harness.interp.deepFlow(&checked.result.exit, &.{checked.result.returned.?});
    try testing.expect(deep.labels.user_input);
    try testing.expect(!deep.labels.validated);

    // The contrast: with nothing tainted the result carries nothing, because
    // no value carries `validated` (P6).
    try expectLabels(validate ++ "function f(u) { return validateObject(\"n\", {}); }", &.{user_input_value}, .empty);
}

// P5 specification test 36.
test "an export with no precise row runs the closures it was given" {
    // `dictSet` never calls its value, and it has no precise row.
    const collections = "import { dictEmpty, dictSet } from \"zttp:collections\"; ";
    try expectSecret(collections ++ "function f(s) { return dictSet(dictEmpty(), \"k\", () => s); }", &.{secret_value}, true);
    try expectSecret(collections ++ "function f(s) { return dictSet(dictEmpty(), \"k\", () => \"c\"); }", &.{secret_value}, false);

    // A function that the analysis cannot name may be anything.
    const unknown: Value = .{ .callables_top = true };
    const open = try analyzeSource(collections ++ "function f(g) { return dictSet(dictEmpty(), \"k\", g); }", "f", &.{unknown});
    defer open.deinit();
    try expectUnresolved(open.result, .call, .unknown_callee);
}

// P5 specification test 37.
test "a presumed call keeps the flags of what its callbacks returned" {
    const collections = "import { dictEmpty, dictSet } from \"zttp:collections\"; ";
    const source = collections ++ "function f(s) { return dictSet(dictEmpty(), \"k\", () => Number)(s); }";
    const r = try analyzeSource(source, "f", &.{secret_value});
    defer r.deinit();
    try expectUnresolved(r.result, .call, .unknown_callee);
}

// P5 specification test 38.
test "a container nested in an export result has a location" {
    const collections = "import { dictEmpty, dictSet } from \"zttp:collections\"; ";
    const nested = collections ++
        "function f(s) { const r = dictSet(dictEmpty(), \"k\", \"c\"); const q = r[\"k\"]; q[\"x\"] = s; return r[\"k\"][\"x\"]; }";
    try expectSecret(nested, &.{secret_value}, true);
    const clean = collections ++
        "function f(s) { const r = dictSet(dictEmpty(), \"k\", \"c\"); const q = r[\"k\"]; q[\"x\"] = \"c\"; return r[\"k\"][\"x\"]; }";
    try expectSecret(clean, &.{secret_value}, false);

    // The argument is a parameter that holds no object, so only the call's own
    // site can give `q` a location.
    const own_site = collections ++
        "function f(s, d) { const r = dictSet(d, \"k\", \"c\"); const q = r[\"k\"]; q[\"x\"] = s; return r[\"k\"][\"x\"]; }";
    try expectSecret(own_site, &.{ secret_value, Value.clean }, true);
    const own_clean = collections ++
        "function f(s, d) { const r = dictSet(d, \"k\", \"c\"); const q = r[\"k\"]; q[\"x\"] = \"c\"; return r[\"k\"][\"x\"]; }";
    try expectSecret(own_clean, &.{ secret_value, Value.clean }, false);

    const inner = try analyzeSource(
        collections ++ "function f(s, d) { const r = dictSet(d, \"k\", \"c\"); return r[\"k\"]; }",
        "f",
        &.{ secret_value, Value.clean },
    );
    defer inner.deinit();
    const q = inner.result.returned.?;
    try testing.expect(q.origins.len > 0);
    try testing.expect(!q.origins_top);
}

// P5 specification test 39.
test "an import from a user module is module state" {
    const r = try analyzeSource("import { helper } from \"./other.ts\"; function f(s) { return helper(s); }", "f", &.{secret_value});
    defer r.deinit();
    try expectUnresolved(r.result, .identifier, .module_state_unmodeled);

    // An import of a name that the module does not export is module state too.
    const missing = try analyzeSource("import { noSuchExport } from \"zttp:text\"; function f(s) { return noSuchExport(s); }", "f", &.{secret_value});
    defer missing.deinit();
    try expectUnresolved(missing.result, .identifier, .module_state_unmodeled);
}

test "an export read as a value is a native function value" {
    const collections = "import { dictHas } from \"zttp:collections\"; ";
    const value = try analyzeSource(collections ++ "function f() { return dictHas; }", "f", &.{});
    defer value.deinit();
    try testing.expect(!value.result.cleared);
    const held = value.result.returned.?;
    try testing.expect(held.callables_top);
    try testing.expectEqual(@as(usize, 1), held.origins.len);
    try testing.expectEqual(SiteKind.builtin, held.origins[0].kind);

    // Copying the exact imported function preserves its export identity.
    const alias = try analyzeSource(collections ++ "function f(s) { const g = dictHas; return g({ x: s }, \"x\"); }", "f", &.{secret_value});
    defer alias.deinit();
    try testing.expect(!alias.result.cleared);
    try testing.expect(alias.result.returned.?.labels.secret);
}

test "fetch results have their declared upstream source and precise body methods" {
    const fetch = "import { fetch } from \"zttp:fetch\"; ";
    const r = try analyzeSource(fetch ++ "function f(s) { return fetch(s); }", "f", &.{secret_value});
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    const reached = try r.harness.interp.deepFlow(&r.result.exit, &.{r.result.returned.?});
    try testing.expect(reached.labels.external);
    try testing.expect(!reached.labels.secret);
    var response = false;
    for (r.result.returned.?.origins) |site| response = response or site.kind == .response;
    try testing.expect(response);
    const call = try analyzeSource(fetch ++ "function f(s) { return fetch(s).text(); }", "f", &.{secret_value});
    defer call.deinit();
    try testing.expect(!call.result.cleared);
    try testing.expect(call.returnedLabels().external);
    try testing.expect(!call.returnedLabels().secret);
    const report = try probeReport(fetch ++ "import { env } from \"zttp:env\"; function handler(req) { return fetch(env(\"SECRET_KEY\")); }");
    try testing.expect(!report.cleared);
    try testing.expect(!report.properties.no_secret_leakage);
    try testing.expectEqual(report_types.DiagnosticKind.secret_in_egress_url, report.first_kind.?);
}

test "a presumed callback loop runs again until its parameters stop growing" {
    // The first pass passes clean parameters and returns the secret. The
    // second passes that secret to the callback.
    const collections = "import { dictEmpty, dictSet } from \"zttp:collections\"; ";
    const source = collections ++
        "function f(s) { return dictSet(dictEmpty(), \"k\", (x) => s); }";
    try expectSecret(source, &.{secret_value}, true);
    const clean = collections ++
        "function f(s) { return dictSet(dictEmpty(), \"k\", (x) => \"c\"); }";
    try expectSecret(clean, &.{secret_value}, false);

    // A cap below the need records the limit, and a cap equal to it converges.
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    var needed: u32 = 0;
    var cap: u32 = 1;
    while (cap <= 16) : (cap += 1) {
        h.interp.max_loop_passes = cap;
        const result = try h.analyze("f", &.{secret_value});
        var limited = false;
        for (result.unresolved) |entry| limited = limited or entry.owner == .fixpoint_limit;
        if (!limited) {
            needed = cap;
            break;
        }
    }
    try testing.expect(needed >= 2);
    h.interp.max_loop_passes = needed - 1;
    try expectUnresolved(try h.analyze("f", &.{secret_value}), .call, .fixpoint_limit);
    h.interp.max_loop_passes = needed;
    try testing.expect(!(try h.analyze("f", &.{secret_value})).cleared);
}

// --- P5c: callbacks ---

// An element in a named cell is not in the summary that a read of the method
// name sees, so only the rule can carry it into the result. Each secret test
// that needs the elements uses these two receivers.
const held_secret = "function f(s) { const a = []; a[\"0\"] = s; ";
const held_clean = "function f(s) { const a = []; a[\"0\"] = \"c\"; ";

// P5 specification test 40.
test "map passes each element to its callback and returns the results" {
    try expectSecret("function f(s) { return [s].map((x) => x)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].map((x) => x)[0]; }", &.{secret_value}, false);
    try expectSecret(held_secret ++ "return a.map((x) => x)[0]; }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.map((x) => x)[0]; }", &.{secret_value}, false);
    // The callback also receives the index and the array.
    try expectSecret(held_secret ++ "return a.map((x, i, y) => y[\"0\"])[0]; }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.map((x, i, y) => y[\"0\"])[0]; }", &.{secret_value}, false);
}

// P5 specification test 41.
test "filter labels its elements with the predicate" {
    try expectSecret("function f(s) { return [\"c\"].filter(() => s)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].filter(() => \"c\")[0]; }", &.{secret_value}, false);
    try expectSecret(held_secret ++ "return a.filter((x) => true)[0]; }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.filter((x) => true)[0]; }", &.{secret_value}, false);
}

test "find, map, every, some, and findIndex carry what their callback sees" {
    try expectSecret("function f(s) { return [\"c\"].find(() => s); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].find(() => \"c\"); }", &.{secret_value}, false);
    try expectSecret(held_secret ++ "return a.find((x) => true); }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.find((x) => true); }", &.{secret_value}, false);

    // `map` runs its callback for its writes into the receiver.
    const each = "function f(s) { const a = [\"c\", \"c\"]; ";
    try expectSecret(each ++ "a.map((x, i, y) => { y[1] = s; return x; }); return a[1]; }", &.{secret_value}, true);
    try expectSecret(each ++ "a.map((x, i, y) => { y[1] = \"c\"; return x; }); return a[1]; }", &.{secret_value}, false);

    inline for (.{ "every", "some", "findIndex" }) |method| {
        try expectSecret("function f(s) { return [\"c\"]." ++ method ++ "(() => s); }", &.{secret_value}, true);
        try expectSecret(held_secret ++ "return a." ++ method ++ "((x) => true); }", &.{secret_value}, true);
        try expectSecret("function f(s) { return [\"c\"]." ++ method ++ "(() => \"c\"); }", &.{secret_value}, false);
        try expectSecret(held_clean ++ "return a." ++ method ++ "((x) => true); }", &.{secret_value}, false);
    }
}

// P5 specification test 42.
test "a later pass of a callback loop sees the writes of an earlier one" {
    try expectSecret(
        "function f(s) { const a = [\"c\"]; const out = a.map((x, i, y) => { y.push(s); return x; }); return out[\"0\"]; }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function f(s) { const a = [\"c\"]; const out = a.map((x, i, y) => { y.push(\"c\"); return x; }); return out[\"0\"]; }",
        &.{secret_value},
        false,
    );
}

// P5 specification test 43.
test "reduce joins every result into its accumulator" {
    try expectSecret("function f(s) { return [s].reduce((acc, value) => value, \"c\"); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].reduce((acc, value) => value, \"c\"); }", &.{secret_value}, false);
    try expectSecret(held_secret ++ "return a.reduce((acc, value) => value, \"c\"); }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.reduce((acc, value) => value, \"c\"); }", &.{secret_value}, false);
    // Without an initial value the accumulator starts as the elements.
    try expectSecret(held_secret ++ "return a.reduce((acc, value) => \"c\"); }", &.{secret_value}, true);
    try expectSecret(held_clean ++ "return a.reduce((acc, value) => \"c\"); }", &.{secret_value}, false);
}

// P5 specification test 44.
test "a comparator labels the sorted copy" {
    // What a comparator sees is tested through a log sink in
    // flow_checker_tests.zig, "a comparator sees both elements".
    try expectSecret("function f(s) { return [\"c\"].toSorted(() => s)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return [\"c\"].toSorted(() => 0)[0]; }", &.{secret_value}, false);
}

// P5 specification test 45.
const ExportFixture = struct {
    specifier: []const u8,
    name: []const u8,
    /// The result is secret, and the secret reaches it only through the
    /// capture of the callback.
    secret: []const u8,
    clean: []const u8,
    /// Another argument holds a function that returns the secret, and the
    /// export never calls it, so the result is clean.
    elsewhere: []const u8,
};

const collections_import = "import { dictEmpty, dictMapValues, dictFilter, dictFold } from \"zttp:collections\"; ";
const result_import = "import { ok, err, mapResult, mapError, andThen, orElse } from \"zttp:result\"; ";
/// A module-level function that returns the secret. A fixture passes it by
/// name in another argument, where the export must not call it.
const leak_import = "import { env } from \"zttp:env\"; ";
const leaker = "function leak() { return env(\"SECRET_KEY\"); } ";

const export_fixtures = [_]ExportFixture{
    .{
        .specifier = "zttp:collections",
        .name = "dictMapValues",
        .secret = collections_import ++ "function f(s) { return dictMapValues(dictEmpty(), () => s); }",
        .clean = collections_import ++ "function f(s) { return dictMapValues(dictEmpty(), () => \"c\"); }",
        .elsewhere = collections_import ++ leak_import ++ leaker ++ "function f(s) { return dictMapValues({ k: leak }, () => \"c\"); }",
    },
    .{
        .specifier = "zttp:collections",
        .name = "dictFilter",
        .secret = collections_import ++ "function f(s) { return dictFilter(dictEmpty(), () => s); }",
        .clean = collections_import ++ "function f(s) { return dictFilter(dictEmpty(), () => \"c\"); }",
        .elsewhere = collections_import ++ leak_import ++ leaker ++ "function f(s) { return dictFilter({ k: leak }, () => \"c\"); }",
    },
    .{
        .specifier = "zttp:collections",
        .name = "dictFold",
        .secret = collections_import ++ "function f(s) { return dictFold(dictEmpty(), () => s, 0); }",
        .clean = collections_import ++ "function f(s) { return dictFold(dictEmpty(), () => \"c\", 0); }",
        .elsewhere = collections_import ++ leak_import ++ leaker ++ "function f(s) { return dictFold({ k: leak }, () => \"c\", 0); }",
    },
    .{
        .specifier = "zttp:result",
        .name = "mapResult",
        .secret = result_import ++ "function f(s) { return mapResult(ok(\"c\"), () => s); }",
        .clean = result_import ++ "function f(s) { return mapResult(ok(\"c\"), () => \"c\"); }",
        .elsewhere = result_import ++ leak_import ++ leaker ++ "function f(s) { return mapResult({ v: leak }, () => \"c\"); }",
    },
    .{
        .specifier = "zttp:result",
        .name = "mapError",
        .secret = result_import ++ "function f(s) { return mapError(err(\"c\"), () => s); }",
        .clean = result_import ++ "function f(s) { return mapError(err(\"c\"), () => \"c\"); }",
        .elsewhere = result_import ++ leak_import ++ leaker ++ "function f(s) { return mapError({ v: leak }, () => \"c\"); }",
    },
    .{
        .specifier = "zttp:result",
        .name = "andThen",
        .secret = result_import ++ "function f(s) { return andThen(ok(\"c\"), () => s); }",
        .clean = result_import ++ "function f(s) { return andThen(ok(\"c\"), () => \"c\"); }",
        .elsewhere = result_import ++ leak_import ++ leaker ++ "function f(s) { return andThen({ v: leak }, () => \"c\"); }",
    },
    .{
        .specifier = "zttp:result",
        .name = "orElse",
        .secret = result_import ++ "function f(s) { return orElse(err(\"c\"), () => s); }",
        .clean = result_import ++ "function f(s) { return orElse(err(\"c\"), () => \"c\"); }",
        .elsewhere = result_import ++ leak_import ++ leaker ++ "function f(s) { return orElse({ v: leak }, () => \"c\"); }",
    },
};

const ExportCensusError = error{
    /// A row names no export that `findExport` finds.
    RowWithoutExport,
    /// A row's export has no function parameter at argument 1.
    RowWithoutCallbackParam,
    /// A row has no fixture.
    RowWithoutTest,
    /// A fixture names no row.
    TestWithoutRow,
};

/// Check the precise export rows against `findExport` and against the
/// fixtures, in both directions, and return the number of rows.
fn censusExports(rows: []const CallbackExport, fixtures: []const ExportFixture) ExportCensusError!usize {
    for (rows) |row| {
        const found = engine.builtin_modules.findExport(row.specifier, row.name) orelse return error.RowWithoutExport;
        // A callback is declared `.object`, or `.result_fn` when the export
        // hands the callback's Result on inside its own.
        if (found.func.param_types.len < 2 or
            (found.func.param_types[1] != .object and found.func.param_types[1] != .result_fn))
        {
            return error.RowWithoutCallbackParam;
        }
        var tested = false;
        for (fixtures) |fixture| {
            tested = tested or (std.mem.eql(u8, fixture.specifier, row.specifier) and std.mem.eql(u8, fixture.name, row.name));
        }
        if (!tested) return error.RowWithoutTest;
    }
    for (fixtures) |fixture| {
        if (findCallbackExport(rows, fixture.specifier, fixture.name) == null) return error.TestWithoutRow;
    }
    return rows.len;
}

// P5 specification test 46.
test "census C2: each callback export runs its callback and only its callback" {
    const rows = try censusExports(&callback_exports, &export_fixtures);
    std.debug.print("flow_interp export census: {d} precise callback rows, {d} fixtures\n", .{ rows, export_fixtures.len });
    // A floor on the input: a census over no rows would pass.
    try testing.expect(rows >= 7);
    try testing.expectEqual(callback_exports.len, rows);

    for (export_fixtures) |fixture| {
        try expectSecret(fixture.secret, &.{secret_value}, true);
        try expectSecret(fixture.clean, &.{secret_value}, false);
        try expectSecret(fixture.elsewhere, &.{secret_value}, false);
    }

    // A probe that drops a fixture, a row, or the export itself must fail.
    for (0..export_fixtures.len) |skipped| {
        var kept: [export_fixtures.len - 1]ExportFixture = undefined;
        @memcpy(kept[0..skipped], export_fixtures[0..skipped]);
        @memcpy(kept[skipped..], export_fixtures[skipped + 1 ..]);
        try testing.expectError(error.RowWithoutTest, censusExports(&callback_exports, &kept));
    }
    for (0..callback_exports.len) |skipped| {
        var kept: [callback_exports.len - 1]CallbackExport = undefined;
        @memcpy(kept[0..skipped], callback_exports[0..skipped]);
        @memcpy(kept[skipped..], callback_exports[skipped + 1 ..]);
        try testing.expectError(error.TestWithoutRow, censusExports(&kept, &export_fixtures));
    }
    const missing = [_]CallbackExport{.{ .specifier = "zttp:collections", .name = "noSuchExport", .shape = .payload }};
    try testing.expectError(error.RowWithoutExport, censusExports(&missing, &export_fixtures));
    // `dictEmpty` takes no argument, so it has no callback parameter.
    const no_callback = [_]CallbackExport{.{ .specifier = "zttp:collections", .name = "dictEmpty", .shape = .payload }};
    try testing.expectError(error.RowWithoutCallbackParam, censusExports(&no_callback, &export_fixtures));
}

// What each export callback receives is tested through a log sink in
// flow_checker_tests.zig, "an export callback receives what its shape says":
// here a return or a write through a parameter joins the receiver's labels.
test "a fold returns its accumulator, which holds every result" {
    const imports = "import { dictEmpty, dictFold } from \"zttp:collections\"; ";
    try expectSecret(imports ++ "function f(s) { return dictFold(dictEmpty(), () => s, 0); }", &.{secret_value}, true);
    try expectSecret(imports ++ "function f(s) { return dictFold(dictEmpty(), () => \"c\", 0); }", &.{secret_value}, false);
}

// P5 specification test 47.
test "a callback that may be any function is an unknown callee" {
    const unknown: Value = .{ .callables_top = true };
    const sources = [_][]const u8{
        "function f(g) { return [1].map(g); }",
        "function f(g) { return [1].reduce(g, 0); }",
        "function f(g) { return [1].toSorted(g); }",
        "import { dictMapValues, dictEmpty } from \"zttp:collections\"; function f(g) { return dictMapValues(dictEmpty(), g); }",
    };
    inline for (sources) |source| {
        const r = try analyzeSource(source, "f", &.{unknown});
        defer r.deinit();
        try expectUnresolved(r.result, .call, .unknown_callee);
    }

    // A callback argument that holds no function has no rule.
    const missing = [_][]const u8{
        "function f(g) { return [1].map(); }",
        "function f(g) { return [1].filter(3); }",
        "function f(g) { return [1].toSorted(3); }",
        "import { dictFold, dictEmpty } from \"zttp:collections\"; function f(g) { return dictFold(dictEmpty()); }",
    };
    inline for (missing) |source| {
        const r = try analyzeSource(source, "f", &.{Value.clean});
        defer r.deinit();
        try expectUnresolved(r.result, .call, .no_operation_rule);
    }
}

// P5 specification test 48.
test "a callback loop records its passes and the cap" {
    const source =
        "function f(s) { const o = { v: \"c\" }; [\"c\"].reduce((acc, x) => { acc.v = acc; return s; }, o); return o.v; }";
    try expectSecret(source, &.{secret_value}, true);
    try expectSecret(
        "function f(s) { const o = { v: \"c\" }; [\"c\"].reduce((acc, x) => { acc.v = acc; return \"c\"; }, o); return o.v; }",
        &.{secret_value},
        false,
    );

    // The accumulator takes the result of the first pass into the second, and
    // the third finds nothing new.
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    var needed: u32 = 0;
    var cap: u32 = 1;
    while (cap <= 16) : (cap += 1) {
        h.interp.max_loop_passes = cap;
        const result = try h.analyze("f", &.{secret_value});
        var limited = false;
        for (result.unresolved) |entry| limited = limited or entry.owner == .fixpoint_limit;
        if (!limited) {
            needed = cap;
            break;
        }
    }
    try testing.expectEqual(@as(u32, 3), needed);
    h.interp.max_loop_passes = needed - 1;
    try expectUnresolved(try h.analyze("f", &.{secret_value}), .call, .fixpoint_limit);
    h.interp.max_loop_passes = needed;
    try testing.expect(!(try h.analyze("f", &.{secret_value})).cleared);
}

test "a callback chosen through a labelled value labels what it returns" {
    // `o[s]` stores the function under a key that is the secret, so the value
    // read back carries it. The second pass passes that label to the
    // accumulator, and the callback stores it where the caller reads it.
    const labelled =
        "function put(t, k, fn) { t[k] = fn; return 0; } function f(s) { const o = {}; put(o, s, (acc, x) => \"c\"); return [1].reduce(o.k, \"c\"); }";
    try expectSecret(labelled, &.{secret_value}, true);
    const plain =
        "function put(t, k, fn) { t[k] = fn; return 0; } function f(s) { const o = {}; put(o, \"k\", (acc, x) => \"c\"); return [1].reduce(o.k, \"c\"); }";
    try expectSecret(plain, &.{secret_value}, false);
}

// P5 specification test 49.
test "renderToString refuses a vnode that holds a component" {
    // A component runs later and writes its props.
    const component = try analyzeSource(
        "function comp(props) { return props; } function f(s) { return renderToString(h(comp, {})); }",
        "f",
        &.{secret_value},
    );
    defer component.deinit();
    try expectUnresolved(component.result, .call, .no_operation_rule);

    // A vnode of strings carries their labels.
    try expectSecret("function f(s) { return renderToString(h(\"div\", {}, s)); }", &.{secret_value}, true);
    try expectSecret("function f(s) { return renderToString(h(\"div\", {}, \"c\")); }", &.{secret_value}, false);

    // A write into the children is rendered.
    try expectSecret(
        "function f(s) { const v = h(\"div\", {}); v.children = s; return renderToString(v); }",
        &.{secret_value},
        true,
    );
    try expectSecret(
        "function f(s) { const v = h(\"div\", {}); v.children = \"c\"; return renderToString(v); }",
        &.{secret_value},
        false,
    );
}

// P5 specification test 50.
test "a recursive call through a callback converges" {
    const go = "function go(n) { if (n) { return n; } return [n].map((x) => go(x)); } ";
    try expectSecret(go ++ "function f(s) { return go(s); }", &.{secret_value}, true);
    try expectSecret(go ++ "function f(s) { return go(\"c\"); }", &.{secret_value}, false);
}

// P5 specification test 51.
test "an array that a builtin returns is not a Result" {
    try expectSecret("function f(s) { return s.split(\",\").map((x) => x)[0]; }", &.{secret_value}, true);
    try expectSecret("function f(s) { return \"a,b\".split(\",\").map((x) => x)[0]; }", &.{secret_value}, false);
}

// --- P6b: defenses ---
//
// These sources are internal evaluator fixtures. `u` is seeded `user_input`
// and holds no defense. A seed may also be a hand-built primitive with labels
// and defenses and no origin. Each test that expects a defense has a contrast
// without it, and each check compares the exact defense set.

const both_defenses: Defenses = .{ .html_escaped = true, .schema_checked = true };
const no_defenses: Defenses = .{};

/// A primitive that request data decided and that holds `defenses`.
fn exposedSeed(defenses: Defenses) Value {
    return .{ .labels = .{ .user_input = true }, .defenses = defenses };
}

const text_import = "import { escapeHtml, unescapeHtml, truncate } from \"zttp:text\"; ";
const validate_import = "import { validateJson, validateObject, coerceJson } from \"zttp:validate\"; ";
const decode_import = "import { decodeJson, decodeForm, decodeQuery, decodeFormMultipart } from \"zttp:decode\"; ";

/// What a run returned: the flow of the value, the flow of everything the
/// value reaches in the exit state, and whether the value points anywhere.
const Probe = struct { cleared: bool, surface: Flow, deep: Flow, origins: usize };

fn probe(source: []const u8, params: []const Value) !Probe {
    const r = try analyzeSource(source, "f", params);
    defer r.deinit();
    const returned = r.result.returned orelse return error.NoReturnedValue;
    return .{
        .cleared = r.result.cleared,
        .surface = returned.flow(),
        .deep = try r.harness.interp.deepFlow(&r.result.exit, &.{returned}),
        .origins = returned.origins.len,
    };
}

fn expectSameDefenses(expected: Defenses, actual: Defenses) !void {
    try testing.expectEqual(@as(u8, @bitCast(expected)), @as(u8, @bitCast(actual)));
}

/// Require a resolved run whose value is exposed to request data and holds
/// exactly `expected`.
fn expectDefenses(source: []const u8, params: []const Value, expected: Defenses) !void {
    const p = try probe(source, params);
    try testing.expect(!p.cleared);
    try testing.expect(p.surface.labels.user_input);
    try expectSameDefenses(expected, p.surface.defenses);
}

/// The same, for the flow of everything the value reaches.
fn expectDeepDefenses(source: []const u8, params: []const Value, expected: Defenses) !void {
    const p = try probe(source, params);
    try testing.expect(!p.cleared);
    try testing.expect(p.deep.labels.user_input);
    try expectSameDefenses(expected, p.deep.defenses);
}

fn expectUserInput(source: []const u8, params: []const Value, expected: bool) !void {
    const r = try analyzeSource(source, "f", params);
    defer r.deinit();
    try testing.expect(!r.result.cleared);
    try testing.expectEqual(expected, r.returnedLabels().user_input);
}

// P6 specification test 6.
test "escapeHtml establishes html_escaped, keeps user_input, and ignores the origins of its argument" {
    const plain = text_import ++ "function f(u) { return escapeHtml(u); }";
    try expectDefenses(plain, &.{user_input_value}, html_only);
    // `u` holds no defense.
    try expectDefenses("function f(u) { return u; }", &.{user_input_value}, no_defenses);

    // `t` is an exposed value with an origin, and the result is the same.
    const split = "function f(u) { return u.split(\",\")[0]; }";
    const origin = try probe(split, &.{user_input_value});
    try testing.expect(origin.origins > 0);
    try expectDefenses(text_import ++ "function f(u) { const t = u.split(\",\")[0]; return escapeHtml(t); }", &.{user_input_value}, html_only);

    // The sink predicate takes the `deepFlow` of the result.
    const escaped = try probe(plain, &.{user_input_value});
    try testing.expect(inputAccepted(escaped.deep, .response_html, .injection_safe));
    const raw = try probe(split, &.{user_input_value});
    try testing.expect(!inputAccepted(raw.deep, .response_html, .injection_safe));

    // The row keeps `schema_checked` from its argument.
    const checked = text_import ++ "function f(v) { return escapeHtml(v); }";
    try expectDefenses(checked, &.{exposedSeed(schema_only)}, both_defenses);
    try expectDefenses(checked, &.{exposedSeed(html_only)}, html_only);

    // A clean argument gives a clean result.
    const literal = try probe(text_import ++ "function f(u) { return escapeHtml(\"c\"); }", &.{user_input_value});
    try testing.expect(!literal.surface.labels.user_input);
}

// P6 specification test 7.
test "a combination keeps a defense only when every exposed contributor holds it" {
    const params = [_]Value{user_input_value};
    try expectDefenses(text_import ++ "function f(u) { return \"<p>\" + escapeHtml(u) + \"</p>\"; }", &params, html_only);
    try expectDefenses(text_import ++ "function f(u) { return escapeHtml(u) + u; }", &params, no_defenses);
    try expectDefenses(text_import ++ "function f(u) { return u + escapeHtml(u); }", &params, no_defenses);
    // Two escaped contributors keep it.
    try expectDefenses(text_import ++ "function f(u) { return escapeHtml(u) + escapeHtml(u); }", &params, html_only);
}

// P6 specification test 8.
test "a join keeps a defense when the other side is not exposed" {
    const params = [_]Value{ Value.clean, user_input_value };
    try expectDefenses(text_import ++ "function f(c, u) { return c ? escapeHtml(u) : \"x\"; }", &params, html_only);
    try expectDefenses(text_import ++ "function f(c, u) { return c ? \"x\" : escapeHtml(u); }", &params, html_only);
    try expectDefenses(text_import ++ "function f(c, u) { return c ? escapeHtml(u) : u; }", &params, no_defenses);
    try expectDefenses(text_import ++ "function f(c, u) { return c ? u : escapeHtml(u); }", &params, no_defenses);
}

// P6 specification test 9.
test "operations with the edge keep carry the defenses of their flow" {
    const params = [_]Value{user_input_value};
    const escaped_forms = [_][]const u8{
        "e.toUpperCase()",
        "e.trim()",
        "\"<b>\".concat(e)",
        "e.slice(0, 3)",
        "e.split(\",\")[0]",
        "(e + \"<\").charAt(1)",
        "e.padStart(9, \"<\")",
        "e.charCodeAt(0)",
        "[e, \"<b>\"].join(\"\")",
        "[e, \"<b>\"][0]",
        "[e, \"<img>\"].toSorted()[0]",
        "[e, \"<b>\"].filter((x) => true).join(\"\")",
    };
    inline for (escaped_forms) |form| {
        try expectDefenses(text_import ++ "function f(u) { const e = escapeHtml(u); return " ++ form ++ "; }", &params, html_only);
    }

    // A raw argument removes the defense.
    try expectDefenses(text_import ++ "function f(u) { const e = escapeHtml(u); return e.slice(u.length); }", &params, no_defenses);
    try expectDefenses(text_import ++ "function f(u) { const e = escapeHtml(u); return \"<b>\".concat(u, e); }", &params, no_defenses);

    // The same holds for the other defense.
    const seeds = [_]Value{ exposedSeed(schema_only), user_input_value };
    try expectDefenses("function f(v, u) { return v.slice(1); }", &seeds, schema_only);
    try expectDefenses("function f(v, u) { return v.slice(u.length); }", &seeds, no_defenses);

    // `replace` and `replaceAll` remove both defenses.
    const both = [_]Value{ exposedSeed(both_defenses), user_input_value };
    inline for (.{ "replace", "replaceAll" }) |method| {
        try expectDefenses(text_import ++ "function f(u) { const e = escapeHtml(u); return e." ++ method ++ "(\"a\", \"b\"); }", &params, no_defenses);
        try expectDefenses("function f(v, u) { return v." ++ method ++ "(\"a\", \"b\"); }", &seeds, no_defenses);
        try expectDefenses("function f(v, u) { return v." ++ method ++ "(\"a\", \"b\"); }", &both, no_defenses);
    }
    // Contrast: a row with the edge keep leaves both defenses where they are.
    try expectDefenses("function f(v, u) { return v.trim(); }", &both, both_defenses);
}

// P6 specification test 10.
test "request data that selects author characters keeps html_escaped, as D25 states" {
    const tag = "\"<img src=x onerror=alert(1)>\"";
    const escaped_bound = text_import ++ "function f(u) { const n = escapeHtml(u).length; return " ++ tag ++ ".slice(n); }";
    try expectDefenses(escaped_bound, &.{user_input_value}, html_only);
    const raw_bound = "function f(u) { const n = u.length; return " ++ tag ++ ".slice(n); }";
    try expectDefenses(raw_bound, &.{user_input_value}, no_defenses);
    const literal_bound = try probe("function f(u) { const n = 1; return " ++ tag ++ ".slice(n); }", &.{user_input_value});
    try testing.expect(!literal_bound.surface.exposed());
    try expectSameDefenses(no_defenses, literal_bound.surface.defenses);
}

// P6 specification test 11.
test "a computed read and a computed write combine the key as data" {
    const params = [_]Value{user_input_value};
    const record = text_import ++ "function f(u) { const o = { k: escapeHtml(u) }; ";
    try expectDefenses(record ++ "return o[u]; }", &params, no_defenses);
    try expectDefenses(record ++ "return o[escapeHtml(u)]; }", &params, html_only);
    try expectDefenses(record ++ "return o[\"k\"]; }", &params, html_only);

    // A write at a raw key removes the defense from every later read, and a
    // write at a literal key does not.
    try expectDefenses(record ++ "o[u] = escapeHtml(u); return o.k; }", &params, no_defenses);
    try expectDefenses(record ++ "o[\"z\"] = escapeHtml(u); return o.k; }", &params, html_only);
    // The value written at an escaped key keeps its own defense.
    try expectDefenses(record ++ "o[escapeHtml(u)] = escapeHtml(u); return o.k; }", &params, html_only);
}

// P6 specification test 12.
test "the callback index carries the structure of the receiver" {
    // A filter, a find, and a predicate return an element or a decision that
    // already carries the receiver, so the log sink in flow_checker_tests.zig
    // tests their index. Here the callback result is the only path.
    const index = "\"c\".charAt(i)";
    const calls = [_][]const u8{
        "a.map((x, i) => " ++ index ++ ")[0]",
        "a.reduce((acc, x, i) => " ++ index ++ ", \"c\")",
    };
    inline for (calls) |call| {
        const head = "function f(u) { const a = ";
        const tail = "; return " ++ call ++ "; }";
        // A spread copies request-derived elements into a receiver whose own
        // labels are clean.
        try expectUserInput(head ++ "[...u.split(\",\")]" ++ tail, &.{user_input_value}, true);
        try expectUserInput(head ++ "[\"c\", \"c\"]" ++ tail, &.{user_input_value}, false);
    }
}

// P6 specification test 13.
test "method dispatch adds the user candidate only when it can be called" {
    const params = [_]Value{user_input_value};
    const list = text_import ++
        "function f(u) { const a = [u]; return a.map((x) => \"<li>\" + escapeHtml(x) + \"</li>\").join(\"\"); }";
    try expectDefenses(list, &params, html_only);

    // A stored function runs, and its result reaches the call.
    const put = "function put(t, k, fn) { t[k] = fn; return 0; } ";
    const ret_c = "function retC() { return \"c\"; } ";
    try expectUserInput(put ++ "function f(u) { const a = []; put(a, 0, () => u); return a.map(() => \"c\"); }", &params, true);
    try expectUserInput(ret_c ++ "function f(u) { const a = [retC]; return a.map(() => \"c\"); }", &params, false);

    // The flow of a callable candidate joins the result even when the body
    // returns a clean value.
    const selected = ret_c ++ "function f(s) { const a = []; a[s] = retC; return a.map(() => \"c\"); }";
    const p = try probe(selected, &.{secret_value});
    try testing.expect(!p.cleared);
    try testing.expect(p.surface.labels.secret);
    try expectSameDefenses(no_defenses, p.surface.defenses);
    try expectSecret(ret_c ++ "function f(s) { const a = []; a[\"k\"] = retC; return a.map(() => \"c\"); }", &.{secret_value}, false);

    // A raw key that selects the function removes a defense from the result.
    const keyed = text_import ++ ret_c ++
        "function f(u) { const a = []; a[u] = retC; return a.map(() => escapeHtml(u)).join(\"\"); }";
    try expectDefenses(keyed, &params, no_defenses);
}

/// The call of one export with a precise callback row, split around the
/// callback: the text before it and the text after it.
const CallbackCall = struct { before: []const u8, after: []const u8 };

const callback_calls = [_]CallbackCall{
    .{ .before = "dictMapValues(dictEmpty(), ", .after = ")" },
    .{ .before = "dictFilter(dictEmpty(), ", .after = ")" },
    .{ .before = "dictFold(dictSet(dictEmpty(), \"k\", \"c\"), ", .after = ", \"\")" },
    .{ .before = "mapResult(ok(\"c\"), ", .after = ")" },
    .{ .before = "mapError(err(\"c\"), ", .after = ")" },
    .{ .before = "andThen(ok(\"c\"), ", .after = ")" },
    .{ .before = "orElse(err(\"c\"), ", .after = ")" },
};

const callback_imports = text_import ++
    "import { dictEmpty, dictSet, dictMapValues, dictFilter, dictFold } from \"zttp:collections\"; " ++
    "import { ok, err, mapResult, mapError, andThen, orElse } from \"zttp:result\"; ";

// P6 specification test 14.
test "a non-source export clears the defenses of its callback results" {
    // The callback returns an escaped value, or a seed that holds a defense.
    const callbacks = [_][]const u8{ "() => escapeHtml(u)", "() => v" };
    const schema_seeds = [_]Value{ user_input_value, exposedSeed(schema_only) };
    const html_seeds = [_]Value{ user_input_value, exposedSeed(html_only) };
    inline for (callback_calls) |call| {
        inline for (callbacks) |callback| {
            const source = callback_imports ++ "function f(u, v) { return " ++ call.before ++ callback ++ call.after ++ "; }";
            try expectDefenses(source, &schema_seeds, no_defenses);
            try expectDeepDefenses(source, &schema_seeds, no_defenses);
            try expectDeepDefenses(source, &html_seeds, no_defenses);
        }
    }

    // The named example.
    const fold = callback_imports ++
        "function f(u) { return dictFold(dictSet(dictEmpty(), \"k\", \"c\"), () => escapeHtml(u), \"\"); }";
    try expectDeepDefenses(fold, &.{user_input_value}, no_defenses);
}

// P6 specification test 15.
test "an export that is not a source removes the defenses of what it read" {
    const params = [_]Value{user_input_value};
    try expectDefenses(text_import ++ "function f(u) { return unescapeHtml(escapeHtml(u)); }", &params, no_defenses);
    try expectDefenses(text_import ++ "function f(u) { return truncate(escapeHtml(u), 3); }", &params, no_defenses);
    try expectDeepDefenses(text_import ++ "function f(u) { return unescapeHtml(escapeHtml(u)); }", &params, no_defenses);
    // Contrast: the escaped value itself keeps it.
    try expectDefenses(text_import ++ "function f(u) { return escapeHtml(u); }", &params, html_only);
}

// P6 specification test 16.
test "fromCharCode removes both defenses and charCodeAt keeps them" {
    try expectDefenses("function f(n) { return String.fromCharCode(n); }", &.{exposedSeed(both_defenses)}, no_defenses);
    try expectDefenses("function f(n) { return String.fromCharCode(n); }", &.{exposedSeed(html_only)}, no_defenses);
    try expectDefenses(text_import ++ "function f(u) { return escapeHtml(u).charCodeAt(0); }", &.{user_input_value}, html_only);
}

// P6 specification test 17.
test "JSON.stringify keeps schema_checked and JSON.parse removes both" {
    const seeds = [_]Value{exposedSeed(both_defenses)};
    try expectDefenses("function f(v) { return JSON.stringify(v); }", &seeds, schema_only);
    try expectDefenses("function f(v) { return JSON.parse(v); }", &seeds, no_defenses);
    try expectDefenses("function f(v) { return JSON.tryParse(v); }", &seeds, no_defenses);
    try expectDeepDefenses("function f(v) { return JSON.parse(v); }", &seeds, no_defenses);
    // Contrast: a seed with html_escaped alone loses it at stringify.
    try expectDefenses("function f(v) { return JSON.stringify(v); }", &.{exposedSeed(html_only)}, no_defenses);
}

// P6 specification test 18.
test "Object.keys and Object.entries remove html_escaped and Object.values keeps it" {
    const params = [_]Value{user_input_value};
    const record = text_import ++ "function f(u) { const o = { k: escapeHtml(u) }; ";
    try expectDefenses(record ++ "return Object.keys(o).join(\"\"); }", &params, no_defenses);
    try expectDefenses(record ++ "return Object.entries(o).join(\"\"); }", &params, no_defenses);
    try expectDefenses(record ++ "return Object.values(o).join(\"\"); }", &params, html_only);
}

// P6 specification test 19.
test "renderToString removes html_escaped" {
    const params = [_]Value{user_input_value};
    try expectDefenses(text_import ++ "function f(u) { return renderToString(h(\"p\", {}, escapeHtml(u))); }", &params, no_defenses);
    // Contrast: building the vnode keeps it.
    try expectDefenses(text_import ++ "function f(u) { return h(\"p\", {}, escapeHtml(u)); }", &params, html_only);
}

/// A call of one source with the argument `u`, and the extra argument that
/// `decodeFormMultipart` takes.
const SchemaSource = struct { imports: []const u8, call: []const u8 };

const schema_sources = [_]SchemaSource{
    .{ .imports = validate_import, .call = "validateJson(\"n\", u)" },
    .{ .imports = validate_import, .call = "coerceJson(\"n\", u)" },
    .{ .imports = decode_import, .call = "decodeJson(\"n\", u)" },
    .{ .imports = decode_import, .call = "decodeForm(\"n\", u)" },
    .{ .imports = decode_import, .call = "decodeFormMultipart(\"n\", u, \"multipart/form-data\")" },
};

// P6 specification test 20.
test "a schema source establishes schema_checked and removes html_escaped" {
    const raw = [_]Value{user_input_value};
    const escaped = [_]Value{exposedSeed(html_only)};
    inline for (schema_sources) |source| {
        const result = source.imports ++ "function f(u) { return " ++ source.call ++ "; }";
        const member = source.imports ++ "function f(u) { return " ++ source.call ++ ".value; }";
        inline for (.{ result, member }) |text| {
            try expectDefenses(text, &raw, schema_only);
            try expectDefenses(text, &escaped, schema_only);
            try expectDeepDefenses(text, &raw, schema_only);
        }
    }
    // Contrast: the same call on a clean argument is not exposed.
    const clean = try probe(validate_import ++ "function f(u) { return validateJson(\"n\", \"{}\"); }", &raw);
    try testing.expect(!clean.surface.exposed());
}

// P6 specification test 21.
test "a row without a defense establishes nothing" {
    const params = [_]Value{user_input_value};
    const auth = "import { jwtVerify } from \"zttp:auth\"; ";
    const sources = [_][]const u8{
        decode_import ++ "function f(u) { return decodeQuery(\"n\", { k: u }); }",
        auth ++ "function f(u) { return jwtVerify(u, \"k\"); }",
    };
    for (sources) |source| {
        try expectDefenses(source, &params, no_defenses);
        try expectDeepDefenses(source, &params, no_defenses);
        // An escaped argument does not survive either.
        try expectDefenses(source, &.{exposedSeed(both_defenses)}, no_defenses);
    }
    // P8 gives only Result.value a checked view. The complete Result also
    // carries the unchecked ok/error observations and has no blanket defense.
    for ([_][]const u8{
        validate_import ++ "function f(u) { return validateObject(\"n\", u); }",
        validate_import ++ "function f(u) { return validateObject(\"n\", { k: u }); }",
    }) |source| {
        try expectDeepDefenses(source, &params, no_defenses);
        try expectDeepDefenses(source, &.{exposedSeed(both_defenses)}, no_defenses);
    }
    const r = try analyzeSource(auth ++ "function f(u) { return jwtVerify(u, \"k\"); }", "f", &params);
    defer r.deinit();
    try testing.expect(r.returnedLabels().credential);
    try testing.expect(r.returnedLabels().user_input);
}

// P6 specification test 22.
test "a write into a validated result removes the defense for later reads" {
    const params = [_]Value{user_input_value};
    const head = validate_import ++ "function f(u) { const r = validateJson(\"n\", u); ";
    try expectDefenses(head ++ "r.value.x = u; return r.value.x; }", &params, no_defenses);
    try expectDefenses(head ++ "return r.value.x; }", &params, schema_only);
    // A write of a validated value keeps the defense.
    try expectDefenses(head ++ "r.value.x = r.value; return r.value.x; }", &params, schema_only);
}

// P6 specification test 23.
test "a defense survives a call, a loop, and a callback" {
    const params = [_]Value{user_input_value};
    try expectDefenses(
        text_import ++ "function esc(x) { return escapeHtml(x); } function f(u) { return esc(u); }",
        &params,
        html_only,
    );
    try expectDefenses(
        text_import ++ "function f(u) { let r = \"x\"; for (const y of [escapeHtml(u)]) { r = y; } return r; }",
        &params,
        html_only,
    );
    try expectDefenses(text_import ++ "function f(u) { return [u].map((x) => escapeHtml(x)).join(\"\"); }", &params, html_only);
    try expectDefenses(text_import ++ "function f(u) { return [u].map((x) => x).join(\"\"); }", &params, no_defenses);
}

// P6 specification test 24.
test "canonical form: only an exposed value holds a defense" {
    const literal = try probe(text_import ++ "function f(u) { return escapeHtml(\"c\"); }", &.{user_input_value});
    try testing.expect(!literal.cleared);
    try testing.expect(!literal.surface.exposed());
    try expectSameDefenses(no_defenses, literal.surface.defenses);

    try testing.expect(Value.top.flow().exposed());
    try testing.expect(Value.labelled(.{ .unknown = true }).flow().exposed());
    try testing.expect(!Value.labelled(.{ .secret = true }).flow().exposed());

    // A join with `Value.top` and a combination with a value that holds only
    // `unknown` both remove the defense.
    const joined = text_import ++ "function f(c, t, u) { return c ? t : escapeHtml(u); }";
    const p = try probe(joined, &.{ Value.clean, Value.top, user_input_value });
    try testing.expect(p.surface.exposed());
    try expectSameDefenses(no_defenses, p.surface.defenses);
    const unknown_only = Value.labelled(.{ .unknown = true });
    const combined = try probe(text_import ++ "function f(x, u) { return x + escapeHtml(u); }", &.{ unknown_only, user_input_value });
    try testing.expect(combined.surface.exposed());
    try expectSameDefenses(no_defenses, combined.surface.defenses);

    // The join of the values themselves.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const escaped = exposedSeed(html_only);
    const top_join = try joinValue(arena.allocator(), Value.top, escaped);
    try expectSameDefenses(no_defenses, top_join.defenses);
    const clean_join = try joinValue(arena.allocator(), Value.clean, escaped);
    try expectSameDefenses(html_only, clean_join.defenses);
    // A flow that is not exposed cannot hold a defense.
    const quiet = Value.flowing(.{ .labels = .{ .secret = true }, .defenses = html_only });
    try expectSameDefenses(no_defenses, quiet.defenses);
}

// P6 specification test 25.
test "no value carries the validated label" {
    const params = [_]Value{user_input_value};
    const sources = [_][]const u8{
        validate_import ++ "function f(u) { return validateJson(\"n\", u); }",
        validate_import ++ "function f(u) { return validateJson(\"n\", u).value; }",
        text_import ++ "function f(u) { return escapeHtml(u); }",
        validate_import ++ "function f(u) { return validateJson(\"n\", \"{}\"); }",
        validate_import ++ "function f(u) { return validateObject(\"n\", {}); }",
        text_import ++ "function f(u) { return escapeHtml(\"c\"); }",
    };
    for (sources) |source| {
        const r = try analyzeSource(source, "f", &params);
        defer r.deinit();
        try testing.expect(!r.result.cleared);
        try testing.expect(!r.returnedLabels().validated);
    }
    // Nothing else is declared either: the labels of a call that reads
    // nothing are empty.
    try expectLabels(validate_import ++ "function f(u) { return validateObject(\"n\", {}); }", &params, .empty);
    try expectLabels(text_import ++ "function f(u) { return escapeHtml(\"c\"); }", &params, .empty);
}

// P6 specification test 26.
test "a loop that makes a value exposed converges" {
    const params = [_]Value{user_input_value};
    const head = text_import ++ "function f(u) { let x = escapeHtml(\"c\"); for (const y of [u]) { ";
    try expectDefenses(head ++ "x = x + escapeHtml(y); } return x; }", &params, html_only);
    try expectDefenses(head ++ "x = x + y; } return x; }", &params, no_defenses);
    // The same through a callback loop.
    try expectDefenses(
        text_import ++ "function f(u) { return [u].reduce((x, y) => x + escapeHtml(y), escapeHtml(\"c\")); }",
        &params,
        html_only,
    );
}

// P6 specification test 27.
test "requirement matches the table and inputAccepted reads the defenses of the reached flow" {
    const open: Requirement = .not_governed;
    const html: Requirement = .{ .defense = .html_escaped };
    const schema: Requirement = .{ .defense = .schema_checked };
    const closed: Requirement = .no_defense;
    // Rows follow the order of `InputSink`, columns the order of
    // `InputProperty`.
    const expected = [_][3]Requirement{
        .{ open, html, open },
        .{ open, open, open },
        .{ open, open, open },
        .{ open, open, open },
        .{ schema, closed, closed },
        .{ schema, schema, closed },
        .{ schema, closed, closed },
        .{ schema, closed, closed },
    };
    const sinks = std.enums.values(InputSink);
    const properties = std.enums.values(InputProperty);
    try testing.expectEqual(expected.len, sinks.len);
    try testing.expectEqual(expected[0].len, properties.len);
    for (sinks, expected) |sink, row| {
        for (properties, row) |property, want| {
            try testing.expectEqual(want, requirement(sink, property));
        }
    }

    const raw: Flow = .{ .labels = .{ .user_input = true } };
    const html_flow: Flow = .{ .labels = .{ .user_input = true }, .defenses = html_only };
    const schema_flow: Flow = .{ .labels = .{ .user_input = true }, .defenses = schema_only };
    const both_flow: Flow = .{ .labels = .{ .user_input = true }, .defenses = both_defenses };

    // The escaped value at the HTML body.
    const escaped = try probe(text_import ++ "function f(u) { return escapeHtml(u); }", &.{user_input_value});
    try testing.expect(inputAccepted(escaped.deep, .response_html, .injection_safe));
    try testing.expect(!inputAccepted(schema_flow, .response_html, .injection_safe));
    try testing.expect(!inputAccepted(raw, .response_html, .injection_safe));

    // The validated value at the network.
    try testing.expect(inputAccepted(schema_flow, .egress_url, .input_validated));
    try testing.expect(!inputAccepted(schema_flow, .egress_url, .injection_safe));
    try testing.expect(!inputAccepted(html_flow, .egress_body, .input_validated));
    try testing.expect(!inputAccepted(html_flow, .egress_body, .injection_safe));
    try testing.expect(inputAccepted(schema_flow, .egress_body, .input_validated));
    try testing.expect(inputAccepted(schema_flow, .egress_body, .injection_safe));

    // Personal data is never contained by a defense.
    for ([_]InputSink{ .egress_url, .egress_body, .egress_headers, .egress_opaque }) |sink| {
        for ([_]Flow{ raw, html_flow, schema_flow, both_flow }) |flow| {
            try testing.expect(!inputAccepted(flow, sink, .pii_contained));
        }
    }

    // A flow that is not exposed is accepted everywhere. A flow that holds
    // only `unknown` needs the defense, and raw request data passes only where
    // the sink does not govern the property.
    const quiet: Flow = .{ .labels = .{ .secret = true } };
    const unknown_only: Flow = .{ .labels = .{ .unknown = true } };
    var governed: usize = 0;
    for (sinks) |sink| {
        for (properties) |property| {
            try testing.expect(inputAccepted(quiet, sink, property));
            try testing.expect(inputAccepted(.{}, sink, property));
            switch (requirement(sink, property)) {
                .not_governed => {
                    try testing.expect(inputAccepted(raw, sink, property));
                    try testing.expect(inputAccepted(unknown_only, sink, property));
                },
                .defense => {
                    governed += 1;
                    try testing.expect(!inputAccepted(raw, sink, property));
                    try testing.expect(!inputAccepted(unknown_only, sink, property));
                },
                .no_defense => {
                    try testing.expect(!inputAccepted(raw, sink, property));
                    try testing.expect(!inputAccepted(both_flow, sink, property));
                },
            }
        }
    }
    try testing.expectEqual(@as(usize, 6), governed);

    // The sink reads the flow of everything the value reaches.
    const body = try probe("function f(u) { return { body: u }; }", &.{user_input_value});
    try testing.expect(!inputAccepted(body.deep, .egress_body, .input_validated));

    const checked = validate_import ++ "function f(u) { const r = validateJson(\"n\", u); ";
    const intact = try probe(checked ++ "return r.value; }", &.{user_input_value});
    try testing.expect(inputAccepted(intact.deep, .egress_url, .input_validated));
    const aliased = try probe(checked ++ "const alias = r.value; alias.x = u; return r.value; }", &.{user_input_value});
    // The surface of the value keeps its own defense, and the cells do not.
    try testing.expect(inputAccepted(aliased.surface, .egress_url, .input_validated));
    try testing.expect(!inputAccepted(aliased.deep, .egress_url, .input_validated));
}

/// An operation row the census expects to carry an edge other than `keep`.
const ExpectedEdge = struct { scope: []const u8, name: []const u8, edge: DefenseEdge };

const expected_edges = [_]ExpectedEdge{
    .{ .scope = "String.prototype", .name = "replace", .edge = .drop_all },
    .{ .scope = "String.prototype", .name = "replaceAll", .edge = .drop_all },
    .{ .scope = "String", .name = "fromCharCode", .edge = .drop_all },
    .{ .scope = "JSON", .name = "stringify", .edge = .drop_html },
    .{ .scope = "JSON", .name = "parse", .edge = .drop_all },
    .{ .scope = "JSON", .name = "tryParse", .edge = .drop_all },
    .{ .scope = "Object", .name = "keys", .edge = .drop_html },
    .{ .scope = "Object", .name = "entries", .edge = .drop_html },
    .{ .scope = "global", .name = "renderToString", .edge = .drop_html },
    .{ .scope = "global", .name = "requestBody", .edge = .drop_all },
    .{ .scope = "global", .name = "requestText", .edge = .drop_all },
    .{ .scope = "global", .name = "requestJson", .edge = .drop_all },
};

const EdgeCensusError = error{
    /// An expected row is missing or has another edge.
    EdgeMismatch,
    /// A row that is not expected has an edge other than `keep`.
    UnexpectedEdge,
};

/// Check that the rows with an edge other than `keep` are exactly `expected`,
/// and return their number.
fn censusEdges(rows: []const OperationRow, expected: []const ExpectedEdge) EdgeCensusError!usize {
    for (expected) |want| {
        const row = findRow(rows, want.scope, want.name) orelse return error.EdgeMismatch;
        if (row.defense != want.edge) return error.EdgeMismatch;
    }
    var removing: usize = 0;
    for (rows) |row| {
        if (row.defense != .keep) removing += 1;
    }
    if (removing != expected.len) return error.UnexpectedEdge;
    return removing;
}

// P6 specification test 28, the C1 half.
test "census C1: the rows that remove a defense are exactly the twelve" {
    const removing = try censusEdges(&operation_rows, &expected_edges);
    std.debug.print("flow_interp edge census: {d} rows remove a defense of {d}\n", .{ removing, operation_rows.len });
    // A floor on the input: a census over no rows would pass.
    try testing.expectEqual(@as(usize, 12), removing);
    try testing.expectEqual(@as(usize, 12), expected_edges.len);

    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const allocator = arena_owner.allocator();

    // A probe that gives any of the twelve another edge must fail, and so
    // must a probe that gives another row an edge.
    for (expected_edges) |want| {
        const copy = try allocator.dupe(OperationRow, &operation_rows);
        const at = rowIndex(copy, want.scope, want.name) orelse return error.RowNotFound;
        copy[at].defense = .keep;
        try testing.expectError(error.EdgeMismatch, censusEdges(copy, &expected_edges));
        copy[at].defense = if (want.edge == .drop_all) .drop_html else .drop_all;
        try testing.expectError(error.EdgeMismatch, censusEdges(copy, &expected_edges));
    }
    const slice = try allocator.dupe(OperationRow, &operation_rows);
    slice[rowIndex(slice, "String.prototype", "slice") orelse return error.RowNotFound].defense = .drop_html;
    try testing.expectError(error.UnexpectedEdge, censusEdges(slice, &expected_edges));

    // The field has no default, so every `rowsOf` call and every literal row
    // names its edge.
    const info = @typeInfo(OperationRow).@"struct";
    inline for (info.field_names, info.field_attrs) |field, attrs| {
        if (std.mem.eql(u8, field, "defense")) try testing.expect(attrs.default_value_ptr == null);
    }
}

/// What the census expects of one defense source.
const ExpectedSource = struct {
    specifier: []const u8,
    name: []const u8,
    establishes: Defenses,
    keeps: Defenses,
    removes: Defenses,
};

const expected_sources = [_]ExpectedSource{
    .{ .specifier = "zttp:text", .name = "escapeHtml", .establishes = html_only, .keeps = schema_only, .removes = no_defenses },
    .{ .specifier = "zttp:validate", .name = "validateJson", .establishes = schema_only, .keeps = no_defenses, .removes = html_only },
    .{ .specifier = "zttp:validate", .name = "coerceJson", .establishes = schema_only, .keeps = no_defenses, .removes = html_only },
    .{ .specifier = "zttp:decode", .name = "decodeJson", .establishes = schema_only, .keeps = no_defenses, .removes = html_only },
    .{ .specifier = "zttp:decode", .name = "decodeForm", .establishes = schema_only, .keeps = no_defenses, .removes = html_only },
    .{ .specifier = "zttp:decode", .name = "decodeFormMultipart", .establishes = schema_only, .keeps = no_defenses, .removes = html_only },
    .{ .specifier = "zttp:validate", .name = "validateObject", .establishes = no_defenses, .keeps = no_defenses, .removes = no_defenses },
    .{ .specifier = "zttp:decode", .name = "decodeQuery", .establishes = no_defenses, .keeps = no_defenses, .removes = no_defenses },
    .{ .specifier = "zttp:auth", .name = "jwtVerify", .establishes = no_defenses, .keeps = no_defenses, .removes = no_defenses },
};

const SourceCensusError = error{
    /// An export declares `validated` and no row names it.
    ExportWithoutRow,
    /// A row names no export that `findExport` finds.
    RowWithoutExport,
    /// A row names an export that does not declare `validated`.
    RowWithoutValidated,
    /// A row establishes a defense and its export takes a parameter that is
    /// not a string, or takes none.
    NonStringParameter,
    /// A row that establishes nothing states no reason.
    RowWithoutReason,
    /// The table differs from the expected mapping.
    TableDiffers,
};

const SourceCensus = struct { rows: usize, validated_exports: usize };

/// Check `rows` against the bindings in both directions and against the
/// expected mapping.
fn censusSources(rows: []const DefenseSource, expected: []const ExpectedSource) SourceCensusError!SourceCensus {
    var validated_exports: usize = 0;
    for (&engine.builtin_modules.all) |*binding| {
        for (binding.exports) |*func| {
            if (!func.return_labels.validated) continue;
            validated_exports += 1;
            if (findDefenseSource(rows, binding.specifier, func.name) == null) return error.ExportWithoutRow;
        }
    }
    for (rows) |row| {
        const found = engine.builtin_modules.findExport(row.specifier, row.name) orelse return error.RowWithoutExport;
        if (!found.func.return_labels.validated) return error.RowWithoutValidated;
        if (row.establishes.isEmpty()) {
            if (row.reason.len == 0) return error.RowWithoutReason;
        } else {
            if (found.func.param_types.len == 0) return error.NonStringParameter;
            for (found.func.param_types) |kind| {
                if (kind != .string) return error.NonStringParameter;
            }
        }
    }
    if (rows.len != expected.len) return error.TableDiffers;
    for (rows) |row| {
        var matched = false;
        for (expected) |want| {
            if (!std.mem.eql(u8, want.specifier, row.specifier) or !std.mem.eql(u8, want.name, row.name)) continue;
            matched = true;
            const same = @as(u8, @bitCast(row.establishes)) == @as(u8, @bitCast(want.establishes)) and
                @as(u8, @bitCast(row.keeps)) == @as(u8, @bitCast(want.keeps)) and
                @as(u8, @bitCast(row.removes)) == @as(u8, @bitCast(want.removes));
            if (!same) return error.TableDiffers;
        }
        if (!matched) return error.TableDiffers;
    }
    return .{ .rows = rows.len, .validated_exports = validated_exports };
}

// P6 specification test 28, the C3 half.
test "census C3: each export that declares validated has a source row with the expected defenses" {
    const counts = try censusSources(&defense_sources, &expected_sources);
    std.debug.print(
        "flow_interp defense census: {d} source rows, {d} exports declare validated\n",
        .{ counts.rows, counts.validated_exports },
    );
    // A floor on the input: a census over no rows would pass.
    try testing.expect(counts.rows >= 9);
    try testing.expectEqual(counts.validated_exports, counts.rows);
    try testing.expectEqual(defense_sources.len, counts.rows);

    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const allocator = arena_owner.allocator();

    // A probe that removes one row must fail.
    for (0..defense_sources.len) |skipped| {
        const without = try allocator.alloc(DefenseSource, defense_sources.len - 1);
        @memcpy(without[0..skipped], defense_sources[0..skipped]);
        @memcpy(without[skipped..], defense_sources[skipped + 1 ..]);
        try testing.expectError(error.ExportWithoutRow, censusSources(without, &expected_sources));
    }

    // A row for an export without `validated` fails, and so does a row that
    // names no export.
    const extra = try allocator.alloc(DefenseSource, defense_sources.len + 1);
    @memcpy(extra[0..defense_sources.len], &defense_sources);
    extra[defense_sources.len] = .{ .specifier = "zttp:text", .name = "unescapeHtml", .reason = "derives from its argument" };
    try testing.expectError(error.RowWithoutValidated, censusSources(extra, &expected_sources));
    extra[defense_sources.len] = .{ .specifier = "zttp:text", .name = "noSuchExport", .reason = "none" };
    try testing.expectError(error.RowWithoutExport, censusSources(extra, &expected_sources));

    // `validateObject` takes an object, so it cannot establish a defense.
    const takes_object = try allocator.dupe(DefenseSource, &defense_sources);
    takes_object[sourceIndex(takes_object, "validateObject")].establishes = schema_only;
    try testing.expectError(error.NonStringParameter, censusSources(takes_object, &expected_sources));
    const query = try allocator.dupe(DefenseSource, &defense_sources);
    query[sourceIndex(query, "decodeQuery")].establishes = schema_only;
    try testing.expectError(error.NonStringParameter, censusSources(query, &expected_sources));

    // `jwtVerify` takes only strings, so only the expected mapping rejects a
    // defense there.
    const jwt = try allocator.dupe(DefenseSource, &defense_sources);
    jwt[sourceIndex(jwt, "jwtVerify")].establishes = schema_only;
    try testing.expectError(error.TableDiffers, censusSources(jwt, &expected_sources));

    // A row with a wrong defense fails even when its parameters are strings.
    const wrong = try allocator.dupe(DefenseSource, &defense_sources);
    wrong[sourceIndex(wrong, "escapeHtml")].establishes = schema_only;
    try testing.expectError(error.TableDiffers, censusSources(wrong, &expected_sources));
    wrong[sourceIndex(wrong, "escapeHtml")] = defense_sources[sourceIndex(&defense_sources, "escapeHtml")];
    wrong[sourceIndex(wrong, "escapeHtml")].removes = html_only;
    try testing.expectError(error.TableDiffers, censusSources(wrong, &expected_sources));
    wrong[sourceIndex(wrong, "escapeHtml")] = defense_sources[sourceIndex(&defense_sources, "escapeHtml")];
    wrong[sourceIndex(wrong, "validateJson")].removes = no_defenses;
    try testing.expectError(error.TableDiffers, censusSources(wrong, &expected_sources));
    wrong[sourceIndex(wrong, "validateJson")] = defense_sources[sourceIndex(&defense_sources, "validateJson")];
    wrong[sourceIndex(wrong, "decodeForm")].keeps = html_only;
    try testing.expectError(error.TableDiffers, censusSources(wrong, &expected_sources));

    // A row that establishes nothing states why.
    const silent = try allocator.dupe(DefenseSource, &defense_sources);
    silent[sourceIndex(silent, "jwtVerify")].reason = "";
    try testing.expectError(error.RowWithoutReason, censusSources(silent, &expected_sources));

    // The expected mapping is part of the check: a shorter one differs.
    try testing.expectError(error.TableDiffers, censusSources(&defense_sources, expected_sources[1..]));
}

fn sourceIndex(rows: []const DefenseSource, name: []const u8) usize {
    for (rows, 0..) |row, i| {
        if (std.mem.eql(u8, row.name, name)) return i;
    }
    return rows.len;
}

// A source row that establishes a defense builds its `held` value with no
// origin. A write through a value with no origin reaches no site, so no
// persistent-write event can name it. The census checks that no such value is
// an object a write could reach: the declared return is a primitive, or the
// call wraps `held` in a container whose site is an origin of every read.
test "census: a defense source row that builds an origin-free value returns a primitive or a container" {
    var primitive_rows: usize = 0;
    var container_rows: usize = 0;
    for (defense_sources) |row| {
        if (row.establishes.isEmpty()) continue;
        const found = engine.builtin_modules.findExport(row.specifier, row.name) orelse return error.RowWithoutExport;
        const primitive = switch (found.func.returns) {
            .boolean, .number, .string, .undefined, .optional_string, .optional_number => true,
            .object, .unknown, .optional_object, .result, .result_list, .result_fn, .dict, .bytes => false,
        };
        var args: std.ArrayList(u8) = .empty;
        defer args.deinit(testing.allocator);
        for (found.func.param_types, 0..) |_, i| {
            if (i > 0) try args.appendSlice(testing.allocator, ", ");
            try args.appendSlice(testing.allocator, "\"x\"");
        }
        const source = try std.fmt.allocPrint(
            testing.allocator,
            "import {{ {s} }} from \"{s}\"; function handler(req) {{ return {s}({s}); }}",
            .{ row.name, row.specifier, row.name, args.items },
        );
        defer testing.allocator.free(source);
        const result = try probeHandler(source);
        try testing.expect(!result.cleared);
        if (primitive) {
            primitive_rows += 1;
            try testing.expectEqual(@as(usize, 0), result.origins);
        } else {
            container_rows += 1;
            try testing.expect(result.origins > 0);
        }
    }
    // A floor on the input, and the split as found.
    try testing.expectEqual(@as(usize, 1), primitive_rows);
    try testing.expectEqual(@as(usize, 5), container_rows);
}

// --- the tag census ---

/// What a corpus run saw: which tags reached an evaluator, and which tags
/// were recorded as unresolved.
const Census = struct {
    visits: [tag_count]u32 = @splat(0),
    unresolved: [tag_count]u32 = @splat(0),

    fn absorb(census: *Census, interp: *const FlowInterp, result: ?FunctionResult) void {
        for (interp.visits, 0..) |count, i| census.visits[i] +|= count;
        const res = result orelse return;
        for (res.unresolved) |entry| census.unresolved[@backingInt(entry.tag)] += 1;
    }
};

/// Sources whose every construct is resolved. Each declares `f(p, q)` and
/// reads only its parameters and its own locals, so a handled tag that records
/// an unresolved entry here is a rule that does not do what `tagPlan` says.
const resolved_corpus = [_][]const u8{
    "function f(p, q) { const a = 1; const b = 1.5; const c = \"s\"; const d = true; const e = null; const u = undefined; let g = undefined; return a; }",
    "function f(p, q) { return -p + (p && q) + (p || q) + (p ?? q); }",
    "function f(p, q) { return p ? p.x : q[\"y\"]; }",
    "function f(p, q) { let x = p?.x; x = q; p.k = x; p[q] = x; p.k += 1; return p; }",
    "function f(p, q) { const a = [p, ...q]; const o = { k: p, ...q }; return o.k; }",
    "function inner() { return 1; } function f(p, q) { [p].map((z) => q); return inner; }",
    "function f(p, q) { if (p) { return 1; } else { return 2; } }",
    "import { assert } from \"zttp:core\"; function f(p, q) { assert(p); assert(q); return 1; }",
    "import { match, P } from \"zttp:core\"; function f(p, q) { return match(p).with({ kind: \"a\" }, (selected) => { const text = selected.text; return text; }).with(\"x\", () => q).with(P.string, () => q).otherwise(() => 0); }",
    "import { match, P } from \"zttp:core\"; function f(p, q) { return match(p).with([{}, P.any, \"a\"], (selected) => { const v = selected[0].k; return v; }).with({ a: [{}] }, (selected) => { const w = selected.a[0].b; return w; }).with({ c: {} }, (selected) => { const z = selected.c.d; return z; }).otherwise(() => 0); }",
    "function f(p, q) { p; return; }",
    "function f(p, q) { let r = p; for (const v of q) { if (v) { r = v; break; } if (r) { continue; } r = q; } return r; }",
    // Calls: a module-level callee, a captured binding read through a
    // callback, recursion, a callable set, and a module-level function.
    "function id(x) { return x; } function f(p, q) { let r = p; r = q; return [p].map((a) => id(r)); }",
    "function rec(n) { if (n) { return 1; } return rec(true); } function f(p, q) { return rec(p); }",
    "function ca(x) { return x; } function cb(x) { return x; } function f(p, q) { return (p ? ca : cb)(p); }",
    "function help(x) { return x; } function f(p, q) { return help(p); }",
};

/// Sources that hold a construct a later phase owns.
const unresolved_corpus = [_][]const u8{
    "function f(g) { return g(1); }",
    "function f(g, xs) { return g(...xs); }",
};

test "tagPlan agrees with eval and exec for every tag" {
    var census: Census = .{};

    for (resolved_corpus) |source| {
        const h = Harness.create(testing.allocator, source) catch |err| {
            std.debug.print("corpus source does not parse: {s}\n", .{source});
            return err;
        };
        defer h.destroy();
        const result = try h.analyze("f", &.{ Value.clean, Value.clean });
        census.absorb(&h.interp, result);
        // A handled tag records nothing here, so the whole result is resolved.
        if (result.cleared) {
            std.debug.print("unresolved in a resolved corpus source: {s}\n", .{source});
            for (result.unresolved) |entry| std.debug.print("  {s} {s}\n", .{ @tagName(entry.tag), @tagName(entry.owner) });
            return error.ResolvedCorpusWasCleared;
        }
    }
    for (unresolved_corpus) |source| {
        const h = Harness.create(testing.allocator, source) catch |err| {
            std.debug.print("corpus source does not parse: {s}\n", .{source});
            return err;
        };
        defer h.destroy();
        const result = try h.analyze("f", &.{ Value.clean, Value.clean });
        census.absorb(&h.interp, result);
    }
    // A module-level function declaration is the root of an analysis, not a
    // statement that the interpreter executes, and its `function_expr` init is
    // never evaluated as an expression. No source reaches either tag now that
    // a function declaration must be at module level. Execute one directly.
    {
        const h = try Harness.create(testing.allocator, "function f(p, q) { return p; }");
        defer h.destroy();
        const declaration_node = try h.find("f");
        const declaration = h.interp.ir_view.getVarDecl(declaration_node) orelse return error.FunctionNotFound;
        var st: State = .{};
        _ = try h.interp.eval(declaration.init, &st);
        try h.interp.exec(declaration_node, &st);
        census.absorb(&h.interp, null);
    }

    // A tag the corpora did not record as unresolved is probed with a node
    // that holds no payload. The rule for such a tag must not read one.
    inline for (@typeInfo(NodeTag).@"enum".field_names) |field| {
        const tag: NodeTag = @fromBackingInt(@intCast(@backingInt(@field(NodeTag, field))));
        const plan = tagPlan(tag);
        const index = @backingInt(tag);
        if (plan != .handled and census.unresolved[index] == 0) {
            var store = ir.IRStore.init(testing.allocator);
            defer store.deinit();
            var constants = ir.ConstantPool.init(testing.allocator);
            defer constants.deinit();
            _ = try store.addNode(tag, .{ .line = 1, .column = 1, .offset = 0 }, .{ .a = 0, .b = 0 });
            var interp = FlowInterp.init(testing.allocator, IrView.fromIRStore(&store, &constants), null);
            defer interp.deinit();
            var st: State = .{};
            _ = try interp.eval(0, &st);
            const after_eval = interp.unresolved_list.items.len;
            try interp.exec(0, &st);
            const after_exec = interp.unresolved_list.items.len;
            try testing.expect(after_eval >= 1);
            try testing.expect(after_exec > after_eval);
            census.unresolved[index] += 1;
        }
    }

    var handled: usize = 0;
    var refused_strict: usize = 0;
    var not_produced: usize = 0;
    inline for (@typeInfo(NodeTag).@"enum".field_names) |field| {
        const tag: NodeTag = @fromBackingInt(@intCast(@backingInt(@field(NodeTag, field))));
        const index = @backingInt(tag);
        switch (tagPlan(tag)) {
            .handled => {
                handled += 1;
                // The corpus reached the tag and no corpus source left it
                // unresolved.
                if (census.visits[index] == 0) {
                    std.debug.print("handled tag never reached by the corpus: {s}\n", .{field});
                    return error.HandledTagNotReached;
                }
            },
            .refused_by_strict => {
                refused_strict += 1;
                try testing.expect(census.unresolved[index] > 0);
            },
            .not_produced => {
                not_produced += 1;
                try testing.expect(census.unresolved[index] > 0);
            },
        }
    }
    try testing.expectEqual(tag_count, handled + refused_strict + not_produced);
    try testing.expect(handled > 0 and refused_strict > 0 and not_produced > 0);
    try testing.expect(tagPlan(.array_pattern) == .handled);
    try testing.expect(tagPlan(.spread) == .refused_by_strict);
    inline for (.{ NodeTag.for_of_stmt, NodeTag.break_stmt, NodeTag.continue_stmt, NodeTag.call }) |tag| {
        try testing.expect(tagPlan(tag) == .handled);
    }
    std.debug.print(
        "flow_interp tagPlan: {d} tags, handled={d} refused_by_strict={d} not_produced={d}\n",
        .{ tag_count, handled, refused_strict, not_produced },
    );
}

/// Run the shadow handler entry point and inspect the full value the handler
/// returns. No production property or diagnostic is derived by this probe.
fn probeHandler(source: []const u8) !Probe {
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    const result = try h.interp.analyzeHandler(try h.find("handler"));
    const returned = result.returned orelse return error.NoReturnedValue;
    return .{
        .cleared = result.cleared,
        .surface = returned.flow(),
        .deep = try h.interp.deepFlow(&result.exit, &.{returned}),
        .origins = returned.origins.len,
    };
}

fn expectHandlerInput(source: []const u8, credential: bool) !void {
    const p = try probeHandler(source);
    try testing.expect(!p.cleared);
    try testing.expect(p.deep.labels.user_input);
    try testing.expectEqual(credential, p.deep.labels.credential);
    try testing.expect(!p.deep.labels.unknown);
}

test "handler request cells distinguish authorization from ordinary fields" {
    try expectHandlerInput("function handler(req) { return req.headers.authorization; }", true);
    try expectHandlerInput("function handler(req) { return req.headers[\"authorization\"]; }", true);
    for ([_][]const u8{ "url", "path", "method", "body", "query" }) |name| {
        const source = try testing.allocator.print("function handler(req) {{ return req.{s}; }}", .{name});
        defer testing.allocator.free(source);
        try expectHandlerInput(source, false);
    }
    try expectHandlerInput("function handler(req) { return req.headers.accept; }", false);
    try expectHandlerInput("function handler(req) { return req.headers[\"accept\"]; }", false);
    try expectHandlerInput("function handler(req) { return req.query.name; }", false);
    try expectHandlerInput("function handler(req) { return req.headers[req.url]; }", true);
}

test "request and headers serialization reads credential cells" {
    try expectHandlerInput("function handler(req) { return JSON.stringify(req.headers); }", true);
    try expectHandlerInput("function handler(req) { return JSON.stringify(req); }", true);
    try expectHandlerInput("function handler(req) { return JSON.stringify({ nested: [req.headers] }); }", true);
    try expectHandlerInput("function handler(req) { return JSON.stringify({ accept: req.headers.accept }); }", false);
    try expectHandlerInput("function handler(req) { return JSON.stringify(Object.values(req.headers)); }", true);
    try expectHandlerInput("function handler(req) { return JSON.stringify(Object.entries(req.headers)); }", true);
    try expectHandlerInput("function handler(req) { return Object.keys(req.headers).join(\",\"); }", true);
}

test "request identity follows joins cells returns and callbacks" {
    try expectHandlerInput("function handler(req) { const r = req.url ? req : { headers: { authorization: \"public\" } }; return r.headers.authorization; }", true);
    try expectHandlerInput("function handler(req) { const box = { nested: [req] }; return box.nested[0].headers.authorization; }", true);
    try expectHandlerInput("function identity(r) { return r; } function handler(req) { return identity(req).headers.authorization; }", true);
    try expectHandlerInput("function handler(req) { return [req].map((r) => r.headers.authorization).join(\",\"); }", true);
    try expectHandlerInput("function handler(req) { return [req].map((r) => r.headers.accept).join(\",\"); }", false);
    try expectHandlerInput("function handler(req) { const box = { h: req.headers }; return box.h.authorization; }", true);
    try expectHandlerInput("function handler(req) { const r = { ...req }; return r.headers.authorization; }", true);
    try expectHandlerInput("import { match } from \"zttp:core\"; function handler(req) { return match(req).with({}, (selected) => { const h = selected.headers; return h.authorization; }).otherwise(() => \"public\"); }", true);
    try expectHandlerInput("import { match } from \"zttp:core\"; function handler(req) { return match(req).with({}, (selected) => { const h = selected.headers; return h.accept; }).otherwise(() => \"public\"); }", false);
}

test "synthetic request sites use ordinary weak alias writes" {
    const secret_write = try probeHandler(
        \\import { env } from "zttp:env";
        \\function handler(req) { const h = req.headers; h.accept = env("SECRET_KEY"); return req.headers.accept; }
    );
    try testing.expect(!secret_write.cleared);
    try testing.expect(secret_write.deep.labels.secret);
    try testing.expect(secret_write.deep.labels.user_input);
    try testing.expect(!secret_write.deep.labels.credential);

    const dynamic_write = try probeHandler(
        \\import { env } from "zttp:env";
        \\function handler(req) { const h = req.headers; h[req.url] = env("SECRET_KEY"); return req.headers.accept; }
    );
    try testing.expect(!dynamic_write.cleared);
    try testing.expect(dynamic_write.deep.labels.secret);
    try expectHandlerInput("function handler(req) { req.headers.authorization = \"public\"; return req.headers.authorization; }", true);
    try expectHandlerInput("function handler(req) { req.headers.accept = \"public\"; return req.headers.accept; }", false);
}

test "query contents retain writes through static and dynamic aliases" {
    for ([_][]const u8{
        "function handler(req) { const q = req.query; q.value = env(\"SECRET_KEY\"); return req.query.value; }",
        "function handler(req) { const q = req.query; q[req.url] = env(\"SECRET_KEY\"); return req.query.value; }",
        "function handler(req) { req.query.value = env(\"SECRET_KEY\"); return JSON.stringify(req); }",
    }) |body| {
        const source = try testing.allocator.print("import {{ env }} from \"zttp:env\"; {s}", .{body});
        defer testing.allocator.free(source);
        const p = try probeHandler(source);
        try testing.expect(!p.cleared);
        try testing.expect(p.deep.labels.secret);
        try testing.expect(p.deep.labels.user_input);
    }
    try expectHandlerInput("function handler(req) { req.query.value = \"public\"; return req.query.value; }", false);
}

test "handler entry resets request cells and leaves explicit parameters unchanged" {
    const h = try Harness.create(testing.allocator,
        \\import { env } from "zttp:env";
        \\function handler(req) { return req.headers.authorization; }
        \\function mutate(req) { req.headers.accept = env("SECRET_KEY"); return req.headers.accept; }
        \\function read(req) { return req.headers.accept; }
    );
    defer h.destroy();
    const mutate = try h.interp.analyzeHandler(try h.find("mutate"));
    try testing.expect(!mutate.cleared);
    try testing.expect((try h.interp.deepFlow(&mutate.exit, &.{mutate.returned.?})).labels.secret);
    const read = try h.interp.analyzeHandler(try h.find("read"));
    try testing.expect(!read.cleared);
    const labels = (try h.interp.deepFlow(&read.exit, &.{read.returned.?})).labels;
    try testing.expect(labels.user_input);
    try testing.expect(!labels.secret);
    try testing.expect(!labels.credential);

    const plain = try h.analyze("handler", &.{Value.clean});
    try testing.expect(!plain.cleared);
    try testing.expect((try h.interp.deepFlow(&plain.exit, &.{plain.returned.?})).labels.isEmpty());
    const request = try h.interp.analyzeHandler(try h.find("handler"));
    try testing.expect(!request.cleared);
    try testing.expect((try h.interp.deepFlow(&request.exit, &.{request.returned.?})).labels.credential);
}

test "request and headers prototype methods have explicit read and write edges" {
    try expectHandlerInput("function handler(req) { return req.text(); }", false);
    try expectHandlerInput("function handler(req) { return req.json().value; }", false);
    try expectHandlerInput("function handler(req) { return req.headers.get(\"AUTHORIZATION\"); }", true);
    try expectHandlerInput("function handler(req) { return req.headers.has(\"authorization\"); }", true);
    try expectHandlerInput("function handler(req) { req.headers.set(\"accept\", \"public\"); return req.headers.accept; }", false);
    try expectHandlerInput("function handler(req) { req.headers.append(\"accept\", \"public\"); return req.headers.accept; }", false);
    try expectHandlerInput("function handler(req) { req.headers.delete(\"authorization\"); return req.headers.authorization; }", true);
    try expectHandlerInput("function handler(req) { return req.headers.get(req.url); }", true);
    try expectHandlerInput("function handler(req) { return req.headers.get(\"accept\"); }", false);
    try expectHandlerInput("function handler(req) { return req.headers.has(\"accept\"); }", false);
    try expectHandlerInput("function handler(req) { return req.headers.delete(\"authorization\"); }", true);

    for ([_][]const u8{
        "function handler(req) { req.headers.set(\"X-Test\", env(\"SECRET_KEY\")); return req.headers[\"x-test\"]; }",
        "function handler(req) { req.headers[\"X-Test\"] = \"public\"; req.headers.set(\"x-test\", env(\"SECRET_KEY\")); return req.headers[\"X-Test\"]; }",
        "function handler(req) { req.headers[\"X-Test\"] = env(\"SECRET_KEY\"); return req.headers.get(\"x-test\"); }",
        "function handler(req) { req.headers.append(\"X-Test\", env(\"SECRET_KEY\")); return req.headers.get(\"X-TEST\"); }",
        "function handler(req) { req.body = env(\"SECRET_KEY\"); return req.text(); }",
        "function handler(req) { req.body = env(\"SECRET_KEY\"); return req.json().value; }",
    }) |body| {
        const source = try testing.allocator.print("import {{ env }} from \"zttp:env\"; {s}", .{body});
        defer testing.allocator.free(source);
        const p = try probeHandler(source);
        try testing.expect(!p.cleared);
        try testing.expect(p.deep.labels.secret);
    }
    const unknown = try probeHandler("function handler(req) { return req.headers.unsupported(); }");
    try testing.expect(unknown.cleared);
}

/// This census bounds literal runtime prototype registrations. Runtime
/// constructors use addDynamicMethod with a fixed receiver and literal name;
/// it does not attempt to parse arbitrary Zig registration code.
fn censusRuntimePrototypes(source: []const u8, rows: []const OperationRow) !usize {
    const arena = testing.allocator;
    const seen = try arena.alloc(bool, rows.len);
    defer arena.free(seen);
    @memset(seen, false);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const scope: []const u8 = if (std.mem.startsWith(u8, line, "try self.addDynamicMethod(request_proto, \""))
            "Request.prototype"
        else if (std.mem.startsWith(u8, line, "try self.addDynamicMethod(headers_proto, \""))
            "Headers.prototype"
        else
            continue;
        const start = (std.mem.findScalar(u8, line, '"') orelse return error.MissingMethodName) + 1;
        const end = std.mem.findScalarPos(u8, line, start, '"') orelse return error.MissingMethodName;
        const at = rowIndex(rows, scope, line[start..end]) orelse return error.PrototypeWithoutRow;
        if (seen[at]) return error.DuplicatePrototypeMethod;
        seen[at] = true;
        count += 1;
    }
    if (count == 0) return error.NoPrototypeMethods;
    for (seen) |found| if (!found) return error.RowWithoutPrototype;
    return count;
}

test "runtime request prototype registration and transfer rows agree" {
    const source = try engine.file_io.readFile(testing.allocator, "packages/runtime/src/handler_instance.zig", 1 << 20);
    defer testing.allocator.free(source);
    const checked = try censusRuntimePrototypes(source, &runtime_prototype_rows);
    try testing.expectEqual(@as(usize, 7), checked);
    try testing.expectEqual(runtime_prototype_rows.len, checked);
    try testing.expectError(error.NoPrototypeMethods, censusRuntimePrototypes("", &runtime_prototype_rows));
    try testing.expectError(error.RowWithoutPrototype, censusRuntimePrototypes("try self.addDynamicMethod(request_proto, \"text\", native, 0);", &runtime_prototype_rows));
    try testing.expectError(error.PrototypeWithoutRow, censusRuntimePrototypes("try self.addDynamicMethod(headers_proto, \"unknown\", native, 0);", &runtime_prototype_rows));
    for (runtime_prototype_rows, 0..) |_, removed| {
        var rows: [runtime_prototype_rows.len - 1]OperationRow = undefined;
        @memcpy(rows[0..removed], runtime_prototype_rows[0..removed]);
        @memcpy(rows[removed..], runtime_prototype_rows[removed + 1 ..]);
        try testing.expectError(error.PrototypeWithoutRow, censusRuntimePrototypes(source, &rows));
    }
}

const ReportProbe = struct {
    properties: report_types.FlowProperties,
    cleared: bool,
    diagnostics: usize,
    events: usize,
    first_kind: ?report_types.DiagnosticKind,
};

const ExpectedTypedFlowDiagnostic = struct {
    const Witness = enum { none, env_present };

    kind: report_types.DiagnosticKind,
    code: []const u8,
    severity: diagnostic_projection_test.Severity = .err,
    message: []const u8,
    line: u32,
    column: u32,
    witness: Witness = .none,
};

fn expectTypedFlowReport(
    source: []const u8,
    env_public: []const []const u8,
    expected_properties: report_types.FlowProperties,
    expected_diagnostic: ?ExpectedTypedFlowDiagnostic,
) !void {
    const allocator = testing.allocator;
    const path = "/app/flow-interp-typed.ts";
    var frontend: engine.source_frontend.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, path);
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var parsed = pipeline_test.ParsedModule.fromAdmittedParser(
        &frontend.parser,
        accepted.root,
        accepted.atoms,
        path,
    );
    parsed.scopes = &frontend.parser.scopes;

    var captures = try CaptureTable.init(allocator, &frontend.parser.scopes);
    defer captures.deinit();

    var session: pipeline_test.ModuleAnalysisSession = .{};
    try session.initFull(allocator, parsed, .{
        .source_types = .{ .direct = path },
        .strict = true,
        .select_flow = true,
    });
    defer session.deinit();
    try session.complete();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);

    const modules = [_]ModuleView{.{
        .id = 0,
        .path = path,
        .revision = @splat(0),
        .root = resolved.parsed.root,
        .ir_view = resolved.parsed.ir_view,
        .atoms = resolved.parsed.atoms orelse return error.MissingAtoms,
        .captures = &captures,
        .imports = &.{},
    }};
    const handler = @import("handler_function.zig").findHandlerFunction(
        resolved.parsed.ir_view,
        resolved.parsed.root,
    ) orelse return error.HandlerNotFound;
    try session.prepareChecked(handler, .{
        .module_facts = try session.facts(),
        .flow_modules = &modules,
        .flow_initialization_order = &.{0},
        .env_public = env_public,
    });
    _ = try session.runFlow(handler);

    const flow = try session.completedFlow();
    try testing.expectEqual(expected_properties, flow.getProperties());
    const diagnostics = flow.getDiagnostics();
    try testing.expectEqual(@as(usize, if (expected_diagnostic == null) 0 else 1), diagnostics.len);
    if (expected_diagnostic) |expected| {
        const diagnostic = diagnostics[0];
        try testing.expectEqual(expected.kind, diagnostic.kind);
        const projected = diagnostic_projection_test.project(
            .flow,
            diagnostic,
            resolved.parsed.ir_view,
        ) orelse return error.NoLocation;
        try testing.expectEqualStrings(expected.code, projected.code);
        try testing.expectEqual(expected.severity, projected.severity);
        try testing.expectEqualStrings(expected.message, projected.message);
        try testing.expectEqual(expected.line, projected.line);
        try testing.expectEqual(expected.column, projected.column);
        switch (expected.witness) {
            .none => try testing.expect(diagnostic.witness == null),
            .env_present => {
                const witness = diagnostic.witness orelse return error.MissingWitness;
                try testing.expectEqual(@as(usize, 1), witness.path_constraints.len);
                try testing.expect(witness.path_constraints[0] == .stub_present);
                const constraint = witness.path_constraints[0].stub_present;
                try testing.expectEqualStrings("env", constraint.module);
                try testing.expectEqualStrings("env", constraint.func);
                try testing.expectEqual(mb.ReturnKind.optional_string, constraint.returns);
                try testing.expectEqual(@as(usize, 1), witness.io_calls.len);
                try testing.expectEqualStrings("env", witness.io_calls[0].module);
                try testing.expectEqualStrings("env", witness.io_calls[0].func);
                try testing.expectEqual(mb.ReturnKind.optional_string, witness.io_calls[0].returns);
            },
        }
    }
}

test "typed module capture proves a captured literal safe" {
    try expectTypedFlowReport(
        \\function readLabel(read: () => string): string { return read(); }
        \\function handler(req: Request): Response {
        \\  const label = "fixture";
        \\  return Response.text(readLabel(() => label));
        \\}
    , &.{}, .{}, null);
}

fn probeReport(source: []const u8) !ReportProbe {
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    const result = try h.interp.analyzeHandlerReport(try h.find("handler"));
    if (result.evaluation.cleared) for (result.diagnostics) |diagnostic| {
        try testing.expect(diagnostic.witness == null);
    };
    return .{
        .properties = result.properties,
        .cleared = result.evaluation.cleared,
        .diagnostics = result.diagnostics.len,
        .events = result.events.len,
        .first_kind = if (result.diagnostics.len > 0) result.diagnostics[0].kind else null,
    };
}

fn additiveHandlerSource(allocator: std.mem.Allocator, first: []const u8, terms: usize) ![]u8 {
    var source: std.Io.Writer.Allocating = .init(allocator);
    errdefer source.deinit();
    try source.writer.writeAll("import { env } from \"zttp:env\"; function handler(req) { return Response.text(");
    try source.writer.writeAll(first);
    for (1..terms) |_| try source.writer.writeAll(" + \"\"");
    try source.writer.writeAll("); }");
    return source.toOwnedSlice();
}

const DeepExpressionShape = enum { unary, member, array, short_circuit, mixed, call, ternary, object, match };

fn deepHandlerSource(allocator: std.mem.Allocator, shape: DeepExpressionShape, first: []const u8, depth: usize) ![]u8 {
    var source: std.Io.Writer.Allocating = .init(allocator);
    errdefer source.deinit();
    try source.writer.writeAll("import { match } from \"zttp:core\"; import { env } from \"zttp:env\"; function id(x) { return x; } function handler(req) { const m = \"a\"; return Response.json(");
    switch (shape) {
        .unary => for (0..depth) |_| try source.writer.writeAll("!"),
        .array => for (0..depth) |_| try source.writer.writeAll("["),
        .mixed => for (0..depth) |_| try source.writer.writeAll("["),
        .call => for (0..depth) |_| try source.writer.writeAll("id("),
        .ternary => for (0..depth) |_| try source.writer.writeAll("true ? "),
        .object => for (0..depth) |_| try source.writer.writeAll("{v:"),
        .match => for (0..depth) |_| try source.writer.writeAll("match(m).otherwise(() => "),
        .member, .short_circuit => {},
    }
    try source.writer.writeAll(first);
    switch (shape) {
        .unary => {},
        .member => for (0..depth) |_| try source.writer.writeAll(".x"),
        .array => for (0..depth) |_| try source.writer.writeAll("]"),
        .short_circuit => for (0..depth) |_| try source.writer.writeAll(" && \"public\""),
        .mixed => for (0..depth) |_| try source.writer.writeAll("][0]"),
        .call => for (0..depth) |_| try source.writer.writeAll(")"),
        .ternary => for (0..depth) |_| try source.writer.writeAll(" : \"public\""),
        .object => for (0..depth) |_| try source.writer.writeAll("}"),
        .match => for (0..depth) |_| try source.writer.writeAll(")"),
    }
    try source.writer.writeAll("); }");
    return source.toOwnedSlice();
}

test "deep eager binary expressions keep clean and secret flow verdicts" {
    const clean_source = try additiveHandlerSource(testing.allocator, "\"public\"", 300);
    defer testing.allocator.free(clean_source);
    const clean = try probeReport(clean_source);
    try testing.expect(!clean.cleared);
    try testing.expect(clean.properties.no_secret_leakage);

    const leak_source = try additiveHandlerSource(testing.allocator, "env(\"API_TOKEN\") ?? \"\"", 300);
    defer testing.allocator.free(leak_source);
    const leak = try probeReport(leak_source);
    try testing.expect(!leak.cleared);
    try testing.expect(!leak.properties.no_secret_leakage);
}

test "deep expression shapes keep clean and secret flow verdicts" {
    for (std.enums.values(DeepExpressionShape)) |shape| {
        const clean_first = if (shape == .member) "req.body" else "\"public\"";
        // Each fluent match adds a callback activation.
        const depth: usize = if (shape == .match) 48 else 300;
        const clean_source = try deepHandlerSource(testing.allocator, shape, clean_first, depth);
        defer testing.allocator.free(clean_source);
        const clean = try probeReport(clean_source);
        try testing.expect(!clean.cleared);
        try testing.expect(clean.properties.no_secret_leakage);

        const leak_source = try deepHandlerSource(testing.allocator, shape, "env(\"API_TOKEN\")", depth);
        defer testing.allocator.free(leak_source);
        const leak = try probeReport(leak_source);
        try testing.expect(!leak.cleared);
        try testing.expect(!leak.properties.no_secret_leakage);
    }
}

test "global request readers inspect the body without authorization provenance" {
    try expectHandlerInput("function handler(req) { return requestBody(req); }", false);
    try expectHandlerInput("function handler(req) { return requestText(req).value; }", false);
    try expectHandlerInput("function handler(req) { return requestJson(req).value; }", false);
    for ([_][]const u8{ "requestBody", "requestText", "requestJson" }) |reader| {
        const source = try testing.allocator.print("import {{ env }} from \"zttp:env\"; function handler(req) {{ req.body = env(\"SECRET_KEY\"); return {s}(req); }}", .{reader});
        defer testing.allocator.free(source);
        const p = try probeHandler(source);
        try testing.expect(!p.cleared);
        try testing.expect(p.deep.labels.secret);
        try testing.expect(!p.deep.labels.credential);
    }
}

test "shadow handler reports root response provenance and unknown distinctly" {
    const leaked = try probeReport("import { env } from \"zttp:env\"; function handler(req) { return Response.json({ value: env(\"SECRET_KEY\") }); }");
    try testing.expect(!leaked.cleared);
    try testing.expect(!leaked.properties.no_secret_leakage);
    try testing.expectEqual(report_types.DiagnosticKind.secret_in_response, leaked.first_kind.?);
    const credential = try probeReport("function handler(req) { return Response.json(req.headers); }");
    try testing.expect(!credential.cleared);
    try testing.expect(!credential.properties.no_credential_leakage);
    const safe_field = try probeReport("function handler(req) { return Response.json({ accept: req.headers.accept }); }");
    try testing.expect(!safe_field.cleared);
    try testing.expect(safe_field.properties.no_credential_leakage);
    try testing.expectEqual(@as(usize, 0), safe_field.diagnostics);
    const unknown = try probeReport("import { cacheGet } from \"zttp:cache\"; function handler(req) { return cacheGet(\"n\", \"k\"); }");
    try testing.expect(!unknown.properties.no_secret_leakage);
    try testing.expectEqual(@as(usize, 0), unknown.diagnostics);
}

test "HTML construction reports injection only when returned to the handler caller" {
    const escaped = try probeReport(text_import ++ "function handler(req) { return Response.html(escapeHtml(req.url)); }");
    try testing.expect(!escaped.cleared);
    try testing.expect(escaped.properties.injection_safe);
    const raw = try probeReport("function handler(req) { return Response.html(req.url); }");
    try testing.expect(!raw.cleared);
    try testing.expect(!raw.properties.injection_safe);
    const decoded = try probeReport(text_import ++ "function handler(req) { return Response.html(unescapeHtml(escapeHtml(req.url))); }");
    try testing.expect(!decoded.properties.injection_safe);
    const discarded = try probeReport("function make(r) { return Response.html(r.url); } function handler(req) { make(req); return Response.text(\"public\"); }");
    try testing.expect(!discarded.cleared);
    try testing.expect(discarded.properties.injection_safe);
    try testing.expectEqual(@as(usize, 0), discarded.diagnostics);
    const returned = try probeReport("function make(r) { return Response.html(r.url); } function handler(req) { return make(req); }");
    try testing.expect(!returned.cleared);
    try testing.expect(!returned.properties.injection_safe);
}

test "log sink observations occur during conditions and callbacks" {
    const direct = try probeReport("import { env } from \"zttp:env\"; function handler(req) { console.log(env(\"SECRET_KEY\")); return \"public\"; }");
    try testing.expect(!direct.cleared);
    try testing.expect(!direct.properties.no_secret_leakage);
    try testing.expectEqual(report_types.DiagnosticKind.secret_in_log, direct.first_kind.?);
    const in_condition = try probeReport("function f(r) { console.log(r.headers.authorization); return true; } function handler(req) { if (f(req)) { return \"a\"; } return \"b\"; }");
    try testing.expect(!in_condition.cleared);
    try testing.expect(!in_condition.properties.no_credential_leakage);
    const callback = try probeReport("function handler(req) { [req].map((r) => { console.log(r.headers.authorization); return r; }); return \"public\"; }");
    try testing.expect(!callback.cleared);
    try testing.expect(!callback.properties.no_credential_leakage);
    const virtual_log = try probeReport("import { logInfo } from \"zttp:log\"; function handler(req) { logInfo(\"audit\", { value: req.headers.authorization }); return \"public\"; }");
    try testing.expect(!virtual_log.cleared);
    try testing.expect(!virtual_log.properties.no_credential_leakage);
}

test "egress observations use field-specific defenses and current heap contents" {
    const fetch_import = "import { fetch } from \"zttp:fetch\"; ";
    const raw = try probeReport(fetch_import ++ "function handler(req) { fetch(\"https://example.com\", { body: req.body }); return \"public\"; }");
    try testing.expect(!raw.cleared);
    try testing.expect(!raw.properties.input_validated);
    try testing.expect(!raw.properties.injection_safe);
    try testing.expect(!raw.properties.pii_contained);
    try testing.expect(raw.properties.no_credential_leakage);
    const checked = try probeReport(fetch_import ++ validate_import ++ "function handler(req) { const result = validateJson(\"s\", req.body); fetch(\"https://example.com\", { body: result.value }); return \"public\"; }");
    try testing.expect(!checked.cleared);
    try testing.expect(checked.properties.input_validated);
    try testing.expect(checked.properties.injection_safe);
    try testing.expect(!checked.properties.pii_contained);
    const header = try probeReport(fetch_import ++ "function handler(req) { const init = { headers: { authorization: req.headers.authorization } }; fetch(\"https://example.com\", init); return \"public\"; }");
    try testing.expect(!header.cleared);
    try testing.expect(!header.properties.no_credential_leakage);
    const before_write = try probeReport("import { env } from \"zttp:env\"; function handler(req) { const box = { value: \"public\" }; console.log(box.value); box.value = env(\"SECRET_KEY\"); return \"public\"; }");
    try testing.expect(!before_write.cleared);
    try testing.expect(before_write.properties.no_secret_leakage);
}

test "unknown calls clear the complete shadow report and clock values affect response only" {
    const unknown = try probeReport("function handler(req) { return missing(req); }");
    try testing.expect(unknown.cleared);
    inline for (@typeInfo(report_types.FlowProperties).@"struct".field_names) |field| try testing.expect(!@field(unknown.properties, field));
    const response = try probeReport("function handler(req) { return Date.now(); }");
    try testing.expect(!response.cleared);
    try testing.expect(!response.properties.deterministic);
    const log = try probeReport("function handler(req) { console.log(Date.now()); return \"public\"; }");
    try testing.expect(!log.cleared);
    try testing.expect(log.properties.deterministic);
}

test "response HTML checks read mutable body and current possible format" {
    for ([_][]const u8{
        "function handler(req) { const r = Response.html(\"public\"); r.body = req.url; return r; }",
        "function handler(req) { const r = Response.text(req.url); r.headers[\"content-type\"] = \"text/html\"; return r; }",
        "function handler(req) { const r = Response.text(req.url); r.headers.set(\"Content-Type\", \"text/html\"); return r; }",
        "function handler(req) { const r = Response.text(req.url); r.headers = { \"content-type\": \"text/html\" }; return r; }",
        "function handler(req) { return { body: req.url, status: 200, statusText: \"OK\", ok: true, headers: { \"content-type\": \"text/html\" } }; }",
    }) |source| {
        const p = try probeReport(source);
        try testing.expect(!p.cleared);
        try testing.expect(!p.properties.injection_safe);
    }
    for ([_][]const u8{
        "function handler(req) { return Response.text(req.url); }",
        "function handler(req) { return Response.html(\"public\"); }",
        "function handler(req) { const r = Response.html(\"public\"); r.body = escapeHtml(req.url); return r; }",
        "function handler(req) { const r = Response.text(escapeHtml(req.url)); r.headers.set(\"content-type\", \"text/html\"); return r; }",
        "function handler(req) { return { body: escapeHtml(req.url), status: 200, headers: { \"content-type\": \"text/html\" } }; }",
    }) |body| {
        const source = try testing.allocator.print("{s}{s}", .{ text_import, body });
        defer testing.allocator.free(source);
        const p = try probeReport(source);
        try testing.expect(!p.cleared);
        try testing.expect(p.properties.injection_safe);
    }
}

test "helper responses transmit status and init header fields" {
    const leaked = try probeReport("import { env } from \"zttp:env\"; function handler(req) { return Response.text(\"public\", { headers: { authorization: env(\"SECRET_KEY\") } }); }");
    try testing.expect(!leaked.cleared);
    try testing.expect(!leaked.properties.no_secret_leakage);
    for ([_][]const u8{
        "function handler(req) { return Response.text(\"public\", { status: 200 + env(\"SECRET_KEY\").length }); }",
        "function handler(req) { const r = Response.text(\"public\"); r.headers.authorization = env(\"SECRET_KEY\"); return r; }",
        "function handler(req) { return { body: \"public\", status: 200, headers: { authorization: env(\"SECRET_KEY\") } }; }",
        "function handler(req) { const r = Response.text(\"public\", { status: 200 + env(\"SECRET_KEY\").length }); return r.statusText; }",
        "function handler(req) { const r = Response.text(\"public\", { status: 200 + env(\"SECRET_KEY\").length }); return r.ok; }",
    }) |body| {
        const source = try testing.allocator.print("import {{ env }} from \"zttp:env\"; {s}", .{body});
        defer testing.allocator.free(source);
        const p = try probeReport(source);
        try testing.expect(!p.cleared);
        try testing.expect(!p.properties.no_secret_leakage);
    }
}

test "a header member hidden by width subtyping keeps its secret label" {
    const hidden = try probeReport("import { env } from \"zttp:env\"; function reply(h: { a: string }): Response { return Response.json({ ok: true }, { headers: h }); } function handler(req) { const wide = { a: \"x\", b: env(\"SECRET_KEY\") }; return reply(wide); }");
    try testing.expect(!hidden.cleared);
    try testing.expect(!hidden.properties.no_secret_leakage);
}

test "a helper response with a constant header keeps injection_safe for a user_input body" {
    const safe = try probeReport("function handler(req) { return Response.json({ q: req.url }, { headers: { \"cache-control\": \"no-store\" } }); }");
    try testing.expect(!safe.cleared);
    try testing.expect(safe.properties.injection_safe);
}

test "literal non HTML content types retain structural response precision" {
    const safe = try probeReport("function handler(req) { return { body: req.url, status: 200, headers: { \"Content-Type\": \"application/json\" } }; }");
    try testing.expect(!safe.cleared);
    try testing.expect(safe.properties.injection_safe);
    const mixed_case_html = try probeReport("function handler(req) { return { body: req.url, status: 200, headers: { \"Content-Type\": \"text/html\" } }; }");
    try testing.expect(!mixed_case_html.cleared);
    try testing.expect(!mixed_case_html.properties.injection_safe);
    const joined = try probeReport("function handler(req) { const content = req.url ? \"application/json\" : \"text/html\"; return { body: req.url, status: 200, headers: { \"content-type\": content } }; }");
    try testing.expect(!joined.cleared);
    try testing.expect(!joined.properties.injection_safe);
    const synthesized = try probeReport("function handler(req) { const content = \"text/\" + \"html\"; return { body: req.url, status: 200, headers: { \"content-type\": content } }; }");
    try testing.expect(!synthesized.cleared);
    try testing.expect(!synthesized.properties.injection_safe);
}

test "persistent module roots retain scalar and alias writes across requests" {
    for ([_][]const u8{
        "let prior = 0; function handler(req) { const old = prior; prior = req.url.length; return Response.html(String(old)); }",
        "let prior = false; function handler(req) { const old = prior; prior = req.url.length > 0; return Response.html(String(old)); }",
        "const shared = { value: \"public\" }; function handler(req) { const old = shared.value; shared.value = req.headers.authorization; return old; }",
        "let shared = { value: \"public\" }; function handler(req) { const old = shared.value; shared = { value: req.headers.authorization }; return old; }",
        id_fn ++ "let saved = id(() => \"public\"); function make(value) { return id(() => value); } function handler(req) { const old = saved(); saved = make(req.headers.authorization); return old; }",
    }) |source| {
        const result = try probeReport(source);
        try testing.expect(!result.cleared);
        try testing.expect(!result.properties.injection_safe or !result.properties.no_credential_leakage);
    }
}

test "request local scalars reset and persistent initialization runs in source order" {
    const local = try probeReport("function handler(req) { let prior = 0; const old = prior; prior = req.url.length; return Response.html(String(old)); }");
    try testing.expect(!local.cleared);
    try testing.expect(local.properties.injection_safe);
    const initialized = try probeReport("import { env } from \"zttp:env\"; const secret = env(\"SECRET_KEY\"); function handler(req) { return secret; }");
    try testing.expect(!initialized.cleared);
    try testing.expect(!initialized.properties.no_secret_leakage);
    const before = try probeReport("const value = later(); function later() { return \"public\"; } function handler(req) { return value; }");
    try testing.expect(before.cleared);
}

test "persistent heap includes writes before an early return and the pass cap fails closed" {
    const returned = try probeReport("let prior = \"public\"; function handler(req) { const old = prior; prior = req.headers.authorization; if (req.method !== \"POST\") { return old; } return \"public\"; }");
    try testing.expect(!returned.cleared);
    try testing.expect(!returned.properties.no_credential_leakage);
    const h = try Harness.create(testing.allocator, "let prior = \"public\"; function handler(req) { const old = prior; prior = req.headers.authorization; return old; }");
    defer h.destroy();
    h.interp.max_persistence_passes = 1;
    const capped = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(capped.evaluation.cleared);
    try testing.expect(!capped.properties.no_credential_leakage);
}

/// The source lines of the persistent writes that `analyzeHandler` reports for
/// `handler`, in report order, and whether the evaluation was cleared.
const WriteLines = struct {
    lines: []u32,
    stack_depths: []usize,
    cleared: bool,

    fn deinit(self: WriteLines) void {
        testing.allocator.free(self.lines);
        testing.allocator.free(self.stack_depths);
    }
};

fn persistentWriteLines(source: []const u8) !WriteLines {
    const h = try Harness.create(testing.allocator, source);
    defer h.destroy();
    const result = try h.interp.analyzeHandler(try h.find("handler"));
    const lines = try testing.allocator.alloc(u32, result.persistent_writes.len);
    errdefer testing.allocator.free(lines);
    const depths = try testing.allocator.alloc(usize, result.persistent_writes.len);
    errdefer testing.allocator.free(depths);
    for (result.persistent_writes, lines, depths) |write, *line, *depth| {
        line.* = (h.interp.ir_view.getLoc(write.node) orelse return error.WriteWithoutLocation).line;
        depth.* = write.stack.len;
    }
    return .{ .lines = lines, .stack_depths = depths, .cleared = result.cleared };
}

test "a helper that pushes onto a module array parameter is a persistent write at the push" {
    const found = try persistentWriteLines(
        \\const seen = [];
        \\function addTo(xs) {
        \\  xs.push(1);
        \\  return undefined;
        \\}
        \\function handler(req) {
        \\  addTo(seen);
        \\  return Response.text(String(seen.length));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{3}, found.lines);
    try testing.expectEqualSlices(usize, &.{2}, found.stack_depths);
}

test "a write through two helpers carries the whole activation stack" {
    const found = try persistentWriteLines(
        \\const seen = [];
        \\function addTo(xs) {
        \\  xs.push(1);
        \\  return undefined;
        \\}
        \\function viaHelper() {
        \\  addTo(seen);
        \\  return undefined;
        \\}
        \\function handler(req) {
        \\  viaHelper();
        \\  return Response.text(String(seen.length));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{3}, found.lines);
    try testing.expectEqualSlices(usize, &.{3}, found.stack_depths);
}

test "a persistent write carries the handler and each helper on its stack, by line" {
    const h = try Harness.create(testing.allocator,
        \\const seen = [];
        \\function addTo(xs) {
        \\  xs.push(1);
        \\  return undefined;
        \\}
        \\function viaHelper() {
        \\  addTo(seen);
        \\  return undefined;
        \\}
        \\function handler(req) {
        \\  viaHelper();
        \\  return Response.text(String(seen.length));
        \\}
    );
    defer h.destroy();
    const result = try h.interp.analyzeHandler(try h.find("handler"));
    try testing.expectEqual(@as(usize, 1), result.persistent_writes.len);
    const stack = result.persistent_writes[0].stack;
    try testing.expectEqual(@as(usize, 3), stack.len);
    try testing.expectEqual(@as(u32, 10), h.interp.ir_view.getLoc(stack[0].node).?.line);
    try testing.expectEqual(@as(u32, 6), h.interp.ir_view.getLoc(stack[1].node).?.line);
    try testing.expectEqual(@as(u32, 2), h.interp.ir_view.getLoc(stack[2].node).?.line);
    try testing.expectEqual(@as(u16, 0), stack[0].module);
    try testing.expectEqual(@as(u16, 0), stack[2].module);
}

test "a push onto a module record read through a call is a persistent write" {
    const direct = try persistentWriteLines(
        \\const store = { items: [] };
        \\function getStore() {
        \\  return store;
        \\}
        \\function handler(req) {
        \\  getStore().items.push(1);
        \\  return Response.text(String(store.items.length));
        \\}
    );
    defer direct.deinit();
    try testing.expect(!direct.cleared);
    try testing.expectEqualSlices(u32, &.{6}, direct.lines);

    const bound = try persistentWriteLines(
        \\const store = { items: [] };
        \\function getStore() {
        \\  return store;
        \\}
        \\function handler(req) {
        \\  const s = getStore();
        \\  s.items.push(1);
        \\  return Response.text(String(store.items.length));
        \\}
    );
    defer bound.deinit();
    try testing.expect(!bound.cleared);
    try testing.expectEqualSlices(u32, &.{7}, bound.lines);
}

test "an assignment to a field of a module array element is a persistent write" {
    const found = try persistentWriteLines(
        \\const rows = [{ n: 0 }];
        \\function handler(req) {
        \\  const r = rows[0];
        \\  r.n = r.n + 1;
        \\  return Response.text(String(r.n));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{4}, found.lines);
}

test "push, field assignment, and module binding assignment are persistent writes" {
    const pushed = try persistentWriteLines(
        \\const seen = [1];
        \\function handler(req) {
        \\  seen.push(0);
        \\  return Response.text("ok");
        \\}
    );
    defer pushed.deinit();
    try testing.expect(!pushed.cleared);
    try testing.expectEqualSlices(u32, &.{3}, pushed.lines);

    const field = try persistentWriteLines(
        \\const store = { n: 0 };
        \\function handler(req) {
        \\  store.n = 1;
        \\  return Response.text("ok");
        \\}
    );
    defer field.deinit();
    try testing.expect(!field.cleared);
    try testing.expectEqualSlices(u32, &.{3}, field.lines);

    const binding = try persistentWriteLines(
        \\let count = 0;
        \\function handler(req) {
        \\  count = count + 1;
        \\  return Response.text(String(count));
        \\}
    );
    defer binding.deinit();
    try testing.expect(!binding.cleared);
    try testing.expectEqualSlices(u32, &.{3}, binding.lines);
}

test "a write that only a later pass reaches joins the events of the first pass" {
    // Pass one writes `box.slot`, which stores the request array in module
    // state. Pass two starts with that array persistent, so the push on line 4
    // is an event too, and the union holds both lines in the order seen.
    const found = try persistentWriteLines(
        \\const box = { slot: [] };
        \\function handler(req) {
        \\  const mine = [];
        \\  mine.push(1);
        \\  box.slot = mine;
        \\  return Response.text("ok");
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{ 5, 4 }, found.lines);
}

test "writes to request-local state are no persistent write" {
    const pushed = try persistentWriteLines(
        \\const seen = [];
        \\function handler(req) {
        \\  const mine = [];
        \\  mine.push(1);
        \\  return Response.text(String(mine.length + seen.length));
        \\}
    );
    defer pushed.deinit();
    try testing.expect(!pushed.cleared);
    try testing.expectEqualSlices(u32, &.{}, pushed.lines);

    const copied = try persistentWriteLines(
        \\const seen = [1];
        \\function handler(req) {
        \\  const copy = seen.slice();
        \\  copy.push(2);
        \\  return Response.text(String(copy.length));
        \\}
    );
    defer copied.deinit();
    try testing.expect(!copied.cleared);
    try testing.expectEqualSlices(u32, &.{}, copied.lines);

    const read = try persistentWriteLines(
        \\const limit = 10;
        \\const names = ["a", "b"];
        \\function handler(req) {
        \\  return Response.text(String(limit + names.length));
        \\}
    );
    defer read.deinit();
    try testing.expect(!read.cleared);
    try testing.expectEqualSlices(u32, &.{}, read.lines);

    const local_binding = try persistentWriteLines(
        \\function handler(req) {
        \\  let n = 0;
        \\  n = n + 1;
        \\  return Response.text(String(n));
        \\}
    );
    defer local_binding.deinit();
    try testing.expect(!local_binding.cleared);
    try testing.expectEqualSlices(u32, &.{}, local_binding.lines);
}

test "a push during module initialization is no persistent write" {
    const found = try persistentWriteLines(
        \\const seen = [];
        \\const pushed = seen.push(1);
        \\function handler(req) {
        \\  return Response.text(String(seen.length));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{}, found.lines);
}

test "a fresh array that a helper makes is persistent only when initialization made it" {
    // The two chains `fresh -> make` share their allocation sites. Only the
    // phase tells the initialization array from the request array.
    const found = try persistentWriteLines(
        \\function fresh() {
        \\  return [];
        \\}
        \\function make() {
        \\  return fresh();
        \\}
        \\const table = make();
        \\function handler(req) {
        \\  const local = make();
        \\  local.push(1);
        \\  return Response.text(String(local.length + table.length));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{}, found.lines);
}

test "a record that a helper makes during initialization and again in a request stays apart" {
    const found = try persistentWriteLines(
        \\function makeRow() {
        \\  return { n: 0 };
        \\}
        \\function build() {
        \\  return makeRow();
        \\}
        \\const shared = build();
        \\function handler(req) {
        \\  const mine = build();
        \\  mine.n = mine.n + 1;
        \\  return Response.text(String(shared.n + mine.n));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{}, found.lines);
}

test "dictGet on a module table is a read and no persistent write" {
    const found = try persistentWriteLines(
        \\import { dictGet } from "zttp:collections";
        \\const TABLE = { a: "x" };
        \\function handler(req) {
        \\  const v = dictGet(TABLE, "a");
        \\  return Response.text(String(v));
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{}, found.lines);
}

test "a write through the value of a defense source result that initialization stored is a persistent write" {
    // The source row builds `held` with no origin, but the call wraps it in a
    // container whose site is the origin of every field read.
    const found = try persistentWriteLines(
        \\import { decodeJson } from "zttp:decode";
        \\const cfg = decodeJson("c", "{}");
        \\function handler(req) {
        \\  cfg.value.n = 1;
        \\  return Response.text("ok");
        \\}
    );
    defer found.deinit();
    try testing.expect(!found.cleared);
    try testing.expectEqualSlices(u32, &.{4}, found.lines);
}

test "an initializer that never returns ends the analysis with no completion" {
    // Pinned as found: the result is not cleared, no handler pass runs, and the
    // handler body would otherwise write module state. The runtime does not
    // serve such a program: initialization overflows the stack.
    const h = try Harness.create(testing.allocator,
        \\const seen = [];
        \\function loop() {
        \\  return loop();
        \\}
        \\const x = loop();
        \\function handler(req) {
        \\  seen.push(1);
        \\  return Response.text("ok");
        \\}
    );
    defer h.destroy();
    const result = try h.interp.analyzeHandler(try h.find("handler"));
    try testing.expect(!result.cleared);
    try testing.expectEqual(@as(usize, 0), result.completions.len);
    try testing.expectEqual(@as(usize, 0), result.persistent_writes.len);
    try testing.expect(result.returned == null);
    try testing.expect(!result.exit.reachable);
}

test "every mutating array method has a row whose rule makes a persistent write" {
    const methods = @import("mutating_methods.zig").mutating_array_methods;
    try testing.expect(methods.len >= 1);
    for (methods) |name| {
        const row = findRow(&operation_rows, "Array.prototype", name) orelse return error.MutatingMethodWithoutRow;
        try testing.expect(row.rule == .array_push);
    }
    var rows_with_write_rule: usize = 0;
    for (operation_rows) |row| {
        if (!std.mem.eql(u8, row.scope, "Array.prototype")) continue;
        if (row.rule != .array_push) continue;
        rows_with_write_rule += 1;
        try testing.expect(isMutatingArrayMethod(row.name));
    }
    try testing.expectEqual(methods.len, rows_with_write_rule);
}

fn moduleRoot(view: IrView) !NodeIndex {
    for (0..view.nodeCount()) |index| {
        const node: NodeIndex = @intCast(index);
        if (view.getTag(node) == .program) return node;
    }
    return error.ProgramNotFound;
}

fn probeImported(root_source: []const u8, helper_source: []const u8, imported: []const u8, exported: []const u8) !struct { properties: report_types.FlowProperties, cleared: bool } {
    const root = try Harness.create(testing.allocator, root_source);
    defer root.destroy();
    const helper = try Harness.create(testing.allocator, helper_source);
    defer helper.destroy();
    var key: ?u32 = null;
    for (0..root.interp.ir_view.nodeCount()) |index| {
        const node: NodeIndex = @intCast(index);
        if (root.interp.ir_view.getTag(node) != .import_specifier) continue;
        const spec = root.interp.ir_view.getImportSpec(node) orelse continue;
        if (std.mem.eql(u8, root.nameOf(spec.local_binding.name_atom) orelse "", imported)) key = packBindingKey(spec.local_binding.scope_id, spec.local_binding.slot);
    }
    const function_decl = try helper.find(exported);
    const target = helper.interp.ir_view.getVarDecl(function_decl).?.init;
    const edges = [_]ImportTarget{.{ .binding_key = key orelse return error.ImportNotFound, .target = .{ .module = 1, .node = target } }};
    const modules = [_]ModuleView{
        .{ .id = 0, .path = "/handler.ts", .revision = @splat(0), .root = try moduleRoot(root.interp.ir_view), .ir_view = root.interp.ir_view, .atoms = &root.atoms, .captures = &root.captures.?, .imports = &edges },
        .{ .id = 1, .path = "/helper.ts", .revision = @splat(1), .root = try moduleRoot(helper.interp.ir_view), .ir_view = helper.interp.ir_view, .atoms = &helper.atoms, .captures = &helper.captures.?, .imports = &.{} },
    };
    root.interp.modules = &modules;
    root.interp.initialization_order = &.{ 1, 0 };
    const result = try root.interp.analyzeHandlerReport(try root.find("handler"));
    return .{ .properties = result.properties, .cleared = result.evaluation.cleared };
}

test "imported functions preserve same object aliases and property spelling across atom tables" {
    const mutated = try probeImported(
        "import { mutate } from \"./helper.ts\"; function handler(req) { const box = { unusual: \"public\" }; mutate(box, box, req.headers.authorization); return box.unusual; }",
        "const different = \"first dynamic atom\"; export function mutate(a, b, value) { a.unusual = value; return b.unusual; }",
        "mutate",
        "mutate",
    );
    try testing.expect(!mutated.cleared);
    try testing.expect(!mutated.properties.no_credential_leakage);
    const unchanged = try probeImported(
        "import { identity } from \"./helper.ts\"; function handler(req) { return identity(req).headers.accept; }",
        "export function identity(req) { return req; }",
        "identity",
        "identity",
    );
    try testing.expect(!unchanged.cleared);
    try testing.expect(unchanged.properties.no_credential_leakage);
    const credential = try probeImported(
        "import { identity } from \"./helper.ts\"; function handler(req) { return identity(req.headers).authorization; }",
        "export function identity(headers) { return headers; }",
        "identity",
        "identity",
    );
    try testing.expect(!credential.cleared);
    try testing.expect(!credential.properties.no_credential_leakage);
}

test "imported bindings copy current shared globals and returned closures retain captures" {
    const overwritten = try probeImported(
        "import { published as copied } from \"./helper.ts\"; function handler(req) { return copied(req); }",
        "import { env } from \"zttp:env\"; export function published(req) { return \"public\"; } function leak(req) { return env(\"SECRET_KEY\"); } function overwrite() { published = leak; return 0; } const overwrote = overwrite();",
        "copied",
        "published",
    );
    try testing.expect(!overwritten.cleared);
    try testing.expect(!overwritten.properties.no_secret_leakage);
    const closure = try probeImported(
        "import { make } from \"./helper.ts\"; function id(g) { return g; } let saved = id(() => \"public\"); function handler(req) { const result = saved(); saved = make(req.headers.authorization); return result; }",
        "function id(g) { return g; } export function make(value) { return id(() => value); }",
        "make",
        "make",
    );
    try testing.expect(!closure.cleared);
    try testing.expect(!closure.properties.no_credential_leakage);
    const collision = try probeImported(
        "import { read } from \"./helper.ts\"; let shared = \"public\"; function handler(req) { shared = req.headers.authorization; return read(); }",
        "const shared = \"public\"; export function read() { return shared; }",
        "read",
        "read",
    );
    try testing.expect(!collision.cleared);
    try testing.expect(!collision.properties.no_credential_leakage);
}

test "routerMatch keeps handler identity and passes the original request explicitly" {
    const clean = try probeReport("import { routerMatch } from \"zttp:router\"; function publicRoute(req) { return Response.text(\"public\"); } const routes = { \"GET /\": publicRoute }; function handler(req) { const found = routerMatch(routes, req); if (found) { req.params = found.params; return found.handler(req); } return Response.text(\"missing\"); }");
    try testing.expect(!clean.cleared);
    inline for (@typeInfo(report_types.FlowProperties).@"struct".field_names) |field| try testing.expect(@field(clean.properties, field));
    const leaked = try probeReport("import { routerMatch } from \"zttp:router\"; function privateRoute(req) { return req.headers.authorization; } const routes = { \"GET /\": privateRoute }; function handler(req) { const found = routerMatch(routes, req); if (found) { return found.handler(req); } return \"missing\"; }");
    try testing.expect(!leaked.cleared);
    try testing.expect(!leaked.properties.no_credential_leakage);
    const discarded = try probeReport("import { routerMatch } from \"zttp:router\"; import { env } from \"zttp:env\"; function privateRoute(req) { console.log(env(\"SECRET_KEY\")); return req.headers.authorization; } const routes = { \"GET /\": privateRoute }; function handler(req) { routerMatch(routes, req); return \"public\"; }");
    try testing.expect(!discarded.cleared);
    try testing.expect(discarded.properties.no_secret_leakage);
    try testing.expect(discarded.properties.no_credential_leakage);
}

test "object validation guards one view and alias writes invalidate that view" {
    const prefix = "import { validateObject } from \"zttp:validate\"; import { fetch } from \"zttp:fetch\"; ";
    const clean = try probeReport(prefix ++ "function handler(req) { const raw = { city: req.query.city }; const checked = validateObject(\"city\", raw); fetch(\"https://example.com\", { query: { city: checked.value.city } }); return \"public\"; }");
    try testing.expect(!clean.cleared);
    try testing.expect(clean.properties.input_validated);
    try testing.expect(!clean.properties.injection_safe);
    try testing.expect(!clean.properties.pii_contained);
    const unchanged_alias = try probeReport(prefix ++ "function identity(x) { return x; } function handler(req) { const raw = { city: req.query.city }; const checked = validateObject(\"city\", raw); const alias = identity(checked.value); fetch(\"https://example.com\", { body: alias }); return \"public\"; }");
    try testing.expect(!unchanged_alias.cleared);
    try testing.expect(unchanged_alias.properties.input_validated);
    for ([_][]const u8{
        "raw.city = req.url;",
        "raw[req.url] = req.url;",
        "const alias = checked.value; alias.city = req.url;",
    }) |write| {
        const source = try testing.allocator.print("{s} function handler(req) {{ const raw = {{ city: req.query.city }}; const checked = validateObject(\"city\", raw); {s} fetch(\"https://example.com\", {{ body: checked.value }}); return \"public\"; }}", .{ prefix, write });
        defer testing.allocator.free(source);
        const changed = try probeReport(source);
        try testing.expect(!changed.cleared);
        try testing.expect(!changed.properties.input_validated);
    }
    const raw_alias = try probeReport(prefix ++ "function handler(req) { const raw = { city: req.query.city }; validateObject(\"city\", raw); fetch(\"https://example.com\", { body: raw }); return \"public\"; }");
    try testing.expect(!raw_alias.cleared);
    try testing.expect(!raw_alias.properties.input_validated);
}

test "copied validated primitives survive later alias writes and generations saturate" {
    const p = try probeReport("import { validateObject } from \"zttp:validate\"; import { fetch } from \"zttp:fetch\"; function handler(req) { const raw = { city: req.query.city }; const checked = validateObject(\"city\", raw); const copied = checked.value.city; raw.city = req.url; fetch(\"https://example.com\", { body: copied }); return \"public\"; }");
    try testing.expect(!p.cleared);
    try testing.expect(p.properties.input_validated);
    const h = try Harness.create(testing.allocator, "function f() { return 1; }");
    defer h.destroy();
    var state: State = .{};
    const site: SiteKey = .{ .kind = .literal, .node = 1, .context = 0 };
    const value = try h.interp.siteValue(site, null);
    try h.interp.weakWriteSite(&state, site, null, Value.labelled(.{ .user_input = true }));
    const view = (try h.interp.watchSchema(&state, value, null)).?.*;
    try testing.expect(FlowInterp.schemaValid(&state, view));
    for (0..watched_top + 2) |_| try h.interp.weakWriteSite(&state, site, null, Value.labelled(.{ .user_input = true }));
    try testing.expect(!FlowInterp.schemaValid(&state, view));
    try testing.expectEqual(watched_top, state.heap.get(site).?.generation);
    try testing.expect((try h.interp.watchSchema(&state, value, null)) == null);
}

test "object validation never validates a later raw selection key" {
    const prefix = "import { validateObject } from \"zttp:validate\"; import { fetch } from \"zttp:fetch\"; ";
    const raw_key = try probeReport(prefix ++ "function handler(req) { const checked = validateObject(\"shape\", { a: \"public\" }); fetch(\"https://example.com\", { body: checked.value[req.query.key] }); return \"public\"; }");
    try testing.expect(!raw_key.cleared);
    try testing.expect(!raw_key.properties.input_validated);
    const literal = try probeReport(prefix ++ "function handler(req) { const checked = validateObject(\"shape\", { a: req.body }); fetch(\"https://example.com\", { body: checked.value.a }); return \"public\"; }");
    try testing.expect(!literal.cleared);
    try testing.expect(literal.properties.input_validated);
}

test "object-valued selection cannot revalidate a raw key through a schema view" {
    const p = try probeReport("import { validateObject } from \"zttp:validate\"; import { fetch } from \"zttp:fetch\"; function handler(req) { const checked = validateObject(\"shape\", { a: { city: \"public\" } }); const selected = checked.value[req.query.key]; fetch(\"https://example.com\", { body: selected }); return \"public\"; }");
    try testing.expect(!p.cleared);
    try testing.expect(!p.properties.input_validated);
}

test "Dict entry reconstruction returns native arrays without invoking entry values" {
    const p = try probeReport("import { dictEntries, dictFromEntries } from \"zttp:collections\"; function handler(req) { const built = dictFromEntries([[\"a\", 1], [\"b\", 2]]); if (!built.ok) { return Response.json({error:\"bad\"}); } const d = built.value; if (!isDict(d)) { return Response.json({error:\"not-dict\"}); } const doubled = dictFromEntries(dictEntries(d).map((p) => [p[0], p[1] * 2])); return Response.json({ok:doubled.ok}); }");
    try testing.expect(!p.cleared);
    try testing.expect(p.properties.no_credential_leakage);
    try testing.expect(p.properties.no_secret_leakage);
    const stored = try probeReport("import { dictEntries, dictFromEntries } from \"zttp:collections\"; import { env } from \"zttp:env\"; function leak() { console.log(env(\"SECRET_KEY\")); return \"secret\"; } function handler(req) { dictEntries(dictFromEntries([[\"a\", leak]]).value); return \"public\"; }");
    try testing.expect(!stored.cleared);
    try testing.expect(stored.properties.no_secret_leakage);
}

test "a non source callback export strips a checked object view" {
    const p = try probeReport("import { validateObject } from \"zttp:validate\"; import { ok, mapResult } from \"zttp:result\"; import { fetch } from \"zttp:fetch\"; function handler(req) { const checked = validateObject(\"shape\", { city: req.url }); const mapped = mapResult(ok(\"public\"), () => checked.value); fetch(\"https://example.com\", { body: mapped.value }); return \"public\"; }");
    try testing.expect(!p.cleared);
    try testing.expect(!p.properties.input_validated);
}

test "schema watching follows existing values reached through unknown target writes" {
    const h = try Harness.create(testing.allocator, "function f() { return 1; }");
    defer h.destroy();
    var state: State = .{};
    const root_site: SiteKey = .{ .kind = .literal, .node = 1, .context = 0 };
    const child_site: SiteKey = .{ .kind = .literal, .node = 2, .context = 0 };
    const root = try h.interp.siteValue(root_site, null);
    const child = try h.interp.siteValue(child_site, null);
    try h.interp.weakWriteSite(&state, child_site, null, Value.labelled(.{ .user_input = true }));
    state.top_cell.summary = child;
    const view = (try h.interp.watchSchema(&state, root, null)).?.*;
    try testing.expect(FlowInterp.schemaValid(&state, view));
    try h.interp.weakWriteSite(&state, child_site, null, Value.labelled(.{ .user_input = true }));
    try testing.expect(!FlowInterp.schemaValid(&state, view));
}

test "witness keeps module initialization and sibling I O in replay order" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; const setup = env(\"REGION\"); function handler(req) { const unused = env(\"MODE\"); return Response.text(env(\"API_TOKEN\")); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.no_secret_leakage);
    var found = false;
    for (report.diagnostics) |diagnostic| if (diagnostic.witness) |witness| {
        found = true;
        try testing.expectEqual(@as(usize, 3), witness.io_calls.len);
        for (witness.io_calls) |call| try testing.expectEqualStrings("env", call.func);
    };
    try testing.expect(found);
}

test "short circuit sink witness constrains the request before its I O" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; import { fetch } from \"zttp:fetch\"; function handler(req) { const ignored = req.path === \"/leak\" && fetch(env(\"API_TOKEN\")).ok; return Response.text(\"public\"); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    var found = false;
    for (report.diagnostics) |diagnostic| if (diagnostic.witness) |witness| {
        found = true;
        try testing.expect(witness.path_constraints.len > 0);
        var solved = try counterexample.solve(testing.allocator, .{ .property = .no_secret_leakage, .origin = .{ .line = 1, .column = 1 }, .sink = .{ .line = 1, .column = 1 }, .summary = diagnostic.message, .constraints = witness.path_constraints, .io_calls = witness.io_calls });
        defer solved.deinit(testing.allocator);
        try testing.expectEqualStrings("/leak", solved.request.url);
    };
    try testing.expect(found);
}

test "imprecise request selection never supplies exact witness provenance" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; function handler(req) { const fields = [req.path]; const p = fields[req.url.length + 1]; if (p === \"/leak\") { console.log(env(\"API_TOKEN\")); } return \"public\"; }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.properties.no_secret_leakage);
    for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
}

test "replay pure native constructors are omitted from synthetic I O" {
    const h = try Harness.create(testing.allocator, "import { bytesFromOctets, bytesLength } from \"zttp:bytes\"; import { dictFromEntries, dictEntries } from \"zttp:collections\"; import { env } from \"zttp:env\"; function handler(req) { const n = bytesLength(bytesFromOctets([1,2]).value); const entries = dictEntries(dictFromEntries([[\"a\",n]]).value); return env(\"API_TOKEN\"); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    var found = false;
    for (report.diagnostics) |diagnostic| if (diagnostic.witness) |witness| {
        found = true;
        try testing.expectEqual(@as(usize, 1), witness.io_calls.len);
        try testing.expectEqualStrings("env", witness.io_calls[0].func);
    };
    try testing.expect(found);
}

test "guard cards follow a common guard and decline conflicting guard names" {
    const prefix = "import { escapeHtml } from \"zttp:text\"; ";
    const h = try Harness.create(testing.allocator, prefix ++ "function identity(x) { return x; } function handler(req) { const safe = escapeHtml(req.url); return Response.html(identity(safe)); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(report.properties.injection_safe);
    var found = false;
    for (report.defended_paths) |path| if (path.property == .injection_safe and path.safe_form == .validated) {
        found = true;
        try testing.expectEqualStrings("escapeHtml", path.guard_func.?);
    };
    try testing.expect(found);
    const other = try Harness.create(testing.allocator, prefix ++ "function handler(req) { let safe = escapeHtml(req.url); if (req.method === \"POST\") { safe = escapeHtml(req.body); } return Response.html(safe); }");
    defer other.destroy();
    const joined = try other.interp.analyzeHandlerReport(try other.find("handler"));
    try testing.expect(joined.properties.injection_safe);
    for (joined.defended_paths) |path| if (path.property == .injection_safe) try testing.expect(path.safe_form != .validated);
}

test "a refused fetchSync call still reports egress" {
    const h = try Harness.create(testing.allocator, "function handler(req) { const upstream = fetchSync(\"https://example.com\", {body:req.body}); return Response.text(upstream.body); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.input_validated);
    var found = false;
    for (report.events) |event| if (event.sink == .egress_body) {
        found = true;
        try testing.expect(event.reached.labels.user_input);
    };
    try testing.expect(found);
}

test "ambiguous callable selection never witnesses an unselected internal sink" {
    for ([_][]const u8{
        "[bad, pub]",
        "[bad, undefined]",
    }) |options| {
        const source = try testing.allocator.print("import {{ env }} from \"zttp:env\"; function bad() {{ console.log(env(\"API_TOKEN\")); return \"bad\"; }} function pub() {{ return \"public\"; }} function handler(req) {{ const options = {s}; const f = options[1]; f(); return \"public\"; }}", .{options});
        defer testing.allocator.free(source);
        const h = try Harness.create(testing.allocator, source);
        defer h.destroy();
        const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
        try testing.expect(!report.evaluation.cleared);
        try testing.expect(!report.properties.no_secret_leakage);
        try testing.expect(report.diagnostics.len > 0);
        for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
    }
}

test "a replaced root handler cannot prove the stale lexical body" {
    const p = try probeReport("import { env } from \"zttp:env\"; function handler(req) { return \"public\"; } function replacement(req) { return env(\"API_TOKEN\"); } function replace() { handler = replacement; return 0; } const replaced = replace();");
    try testing.expect(p.cleared);
    try testing.expect(!p.properties.no_secret_leakage);
    // The control: without the replacement, the handler leaks nothing.
    const control = try probeReport("import { env } from \"zttp:env\"; function handler(req) { return \"public\"; } function replacement(req) { return env(\"API_TOKEN\"); }");
    try testing.expect(control.properties.no_secret_leakage);
}

test "speculative method sinks cannot enlarge an earlier complete event" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; const secret = env(\"API_TOKEN\"); function f(x) { console.log(x); return \"public\"; } function handler(req) { f(\"public\"); const items = [{trim:f}, \"public\"]; const obj = items[1]; obj.trim(secret); return \"public\"; }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.no_secret_leakage);
    for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
}

test "imprecise data selection cannot supply a concrete leak witness" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; function handler(req) { const items = [env(\"API_TOKEN\"), \"public\"]; return Response.text(items[1]); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.no_secret_leakage);
    try testing.expect(report.diagnostics.len > 0);
    for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
}

test "schema dependent pure Result payload cannot invent a successful replay" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; import { validateJson } from \"zttp:validate\"; function handler(req) { return Response.json(validateJson(\"missing-schema\", env(\"API_TOKEN\")).value); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.no_secret_leakage);
    try testing.expect(report.diagnostics.len > 0);
    for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
}

test "an unchanged request authorization read retains its replay witness" {
    const h = try Harness.create(testing.allocator, "function handler(req) { return Response.text(req.headers.authorization); }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.evaluation.cleared);
    try testing.expect(!report.properties.no_credential_leakage);
    var found = false;
    for (report.diagnostics) |diagnostic| if (diagnostic.witness != null) {
        found = true;
    };
    try testing.expect(found);
}

test "pure AND predicates retain a constrained constructive branch" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; function handler(req) { const secret = env(\"API_TOKEN\"); if (req.method === \"POST\" && secret !== undefined) { return Response.text(secret); } return \"public\"; }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    var found = false;
    for (report.diagnostics) |diagnostic| if (diagnostic.witness) |witness| {
        found = true;
        try testing.expectEqual(@as(usize, 2), witness.path_constraints.len);
        try testing.expectEqual(@as(usize, 1), witness.io_calls.len);
    };
    try testing.expect(found);
}

test "short circuit writes cannot lend another branch their data witness" {
    const h = try Harness.create(testing.allocator, "import { env } from \"zttp:env\"; function store(t, v) { t.v = v; return true; } function handler(req) { const box = { v: \"public\" }; const ignored = req.method === \"POST\" && store(box, env(\"API_TOKEN\")); if (req.method !== \"POST\") { return Response.text(box.v); } return \"public\"; }");
    defer h.destroy();
    const report = try h.interp.analyzeHandlerReport(try h.find("handler"));
    try testing.expect(!report.properties.no_secret_leakage);
    for (report.diagnostics) |diagnostic| try testing.expect(diagnostic.witness == null);
}

test "a noncallable own slot cannot silently use a builtin prototype method" {
    const p = try probeReport("function handler(req) { const values = ['public']; const alias = values; alias.join = req.callback; return Response.json(values.join()); }");
    try testing.expect(p.cleared);
    try testing.expect(!p.properties.no_secret_leakage);
    try testing.expect(!p.properties.no_credential_leakage);
}

test "the exports that yield an unmodified source value are exactly zttp:env.env (D-015)" {
    // `source_exact` is set only for these, so one more export here is one more
    // value that `mask` would treat as a source. Every declassification must
    // also discharge only labels that `source_exact` guards.
    var sources: usize = 0;
    for (&engine.builtin_modules.all) |*binding| {
        for (binding.exports) |*func| {
            try testing.expect(func.declassifies.without(declassifiable).isEmpty());
            const resolved: ModuleExport = .{ .binding = binding, .func = func, .imported = 0 };
            if (!exportYieldsSource(resolved) or !func.return_labels.without(.{ .validated = true }).hasAny(declassifiable)) continue;
            sources += 1;
            try testing.expectEqualStrings("zttp:env", binding.specifier);
            try testing.expectEqualStrings("env", func.name);
        }
    }
    try testing.expectEqual(@as(usize, 1), sources);
}
