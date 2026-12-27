//! Spec discharge: takes a contract's declared specs, classified
//! HandlerProperties, and module imports, and emits the per-spec diagnostics
//! that the verifier surfaces as ZTS500 / ZTS501 / ZTS502.
//!
//! Lives next to (not inside) handler_verifier so it can run AFTER the
//! contract is fully built. The verifier runs on the IR before properties
//! are classified; spec discharge needs the classified output, the declared
//! spec set extracted from the handler return type, and the import list to
//! catch contradictions.

const std = @import("std");
const contract_types = @import("zts-contracts").contract_types;
const module_binding = @import("zts-engine").module_binding;
const containsString = @import("zts-base").json_utils.containsString;
const effect_inference = @import("effect_inference.zig");

const HandlerProperties = contract_types.HandlerProperties;
const PropertyCause = contract_types.PropertyCause;
pub const SpecDiagnostic = contract_types.SpecDiagnostic;

/// The v1 spec name set. Each entry maps to a boolean field on
/// HandlerProperties. Names outside this set produce ZTS502.
pub const v1_specs = [_]V1Spec{
    .{ .name = "deterministic", .field = .deterministic, .cause_only = true },
    .{ .name = "read_only", .field = .read_only, .cause_only = true },
    .{ .name = "retry_safe", .field = .retry_safe, .cause_only = true },
    .{ .name = "idempotent", .field = .idempotent, .cause_only = true },
    .{ .name = "state_isolated", .field = .state_isolated, .cause_only = true },
    .{ .name = "fault_covered", .field = .fault_covered, .cause_only = true },
    .{ .name = "authenticated", .field = .authenticated, .cause_only = true, .opt_in = true },
    .{ .name = "pure", .field = .pure, .cause_only = true },
    .{ .name = "stateless", .field = .stateless, .cause_only = true },
    .{ .name = "result_safe", .field = .result_safe, .cause_only = true },
    .{ .name = "optional_safe", .field = .optional_safe, .cause_only = true },
    .{ .name = "no_secret_leakage", .field = .no_secret_leakage, .cause_only = false },
    .{ .name = "no_credential_leakage", .field = .no_credential_leakage, .cause_only = false },
    .{ .name = "input_validated", .field = .input_validated, .cause_only = false },
    .{ .name = "pii_contained", .field = .pii_contained, .cause_only = false },
    .{ .name = "injection_safe", .field = .injection_safe, .cause_only = false },
    .{ .name = "canonical", .field = .canonical, .cause_only = true },
    .{ .name = "cost_bounded", .field = .cost_bounded, .cause_only = true },
};

pub const V1Spec = struct {
    name: []const u8,
    field: PropertyField,
    /// `true` for specs whose failure path produces only a PropertyCause (no
    /// counterexample witness). The HUD renders these with a per-property
    /// `Try: ...` suggestion to keep failures actionable.
    cause_only: bool,
    /// `true` for a spec that only a capsule or `requiredProperties` asks for.
    /// Most handlers are public by design, so the default profile leaves it out.
    opt_in: bool = false,
};

pub const PropertyField = enum {
    deterministic,
    read_only,
    retry_safe,
    idempotent,
    state_isolated,
    fault_covered,
    authenticated,
    pure,
    stateless,
    result_safe,
    optional_safe,
    no_secret_leakage,
    no_credential_leakage,
    input_validated,
    pii_contained,
    injection_safe,
    canonical,
    cost_bounded,

    pub fn lookup(self: PropertyField, properties: HandlerProperties) bool {
        return switch (self) {
            .deterministic => properties.deterministic,
            .read_only => properties.read_only,
            .retry_safe => properties.retry_safe,
            .idempotent => properties.idempotent,
            .state_isolated => properties.state_isolated,
            .fault_covered => properties.fault_covered,
            .authenticated => properties.authenticated,
            .pure => properties.pure,
            .stateless => properties.stateless,
            .result_safe => properties.result_safe,
            .optional_safe => properties.optional_safe,
            .no_secret_leakage => properties.no_secret_leakage,
            .no_credential_leakage => properties.no_credential_leakage,
            .input_validated => properties.input_validated,
            .pii_contained => properties.pii_contained,
            .injection_safe => properties.injection_safe,
            .canonical => properties.canonical,
            .cost_bounded => properties.cost_bounded,
        };
    }
};

// Every `HandlerProperties` field that `PropertyField` leaves out, with the reason. A new field is
// a spec name or appears here.
const not_spec_fields = HandlerProperties.exclusions(
    &.{"has_egress"},
    "an inverse fact that the proof ratchets leave out on purpose",
) ++ HandlerProperties.exclusions(
    &.{"max_io_depth"},
    "a number, not a boolean spec",
) ++ HandlerProperties.exclusions(
    &.{"post_only"},
    "no proof spec names it",
);

comptime {
    if (HandlerProperties.coverageProblem(PropertyField, &not_spec_fields)) |problem| @compileError(problem);
}

const SuggestionRow = struct { name: []const u8, text: []const u8 };

/// One row per property that has a suggestion. `namesCoverageProblem` below fails the build when a
/// `HandlerProperties` field has neither a row nor an exclusion with its reason.
const suggestion_rows = [_]SuggestionRow{
    .{ .name = "deterministic", .text = "remove Date.now(), Math.random(), and performance.now() from the response path." },
    .{ .name = "read_only", .text = "remove writing calls to zttp:cache / zttp:sql, or drop `read_only` from your proof-property set." },
    .{ .name = "retry_safe", .text = "remove writes from the handler, or drop `retry_safe` from the proof-property set." },
    .{ .name = "idempotent", .text = "remove varying reads and writes, or drop `idempotent` from the proof-property set." },
    .{ .name = "state_isolated", .text = "move module-scope state behind zttp:cache." },
    .{ .name = "fault_covered", .text = "add an explicit failure path for every failable I/O call: bind the call to a const in the handler body and branch on its failure before its value is used." },
    .{ .name = "authenticated", .text = "check the caller with `jwtVerify` or `verifyWebhookSignature` in the handler function before each write and before each response with a status below 400, or remove `authenticated` from the capsule." },
    .{ .name = "pure", .text = "remove side effects (virtual-module calls, Date.now, Math.random) from the handler body." },
    .{ .name = "stateless", .text = "move module-scope mutable state into the handler body or behind zttp:cache." },
    .{ .name = "result_safe", .text = "match every Result before unwrapping (no `.value` on an unchecked Result)." },
    .{ .name = "optional_safe", .text = "bind each value that may be undefined to a `const`, then check `=== undefined` before you read it, or use `?.` and `?? fallback`. This property does not check a read on an `unknown` value, `req.headers`, `req.query`, `req.params`, a `null` value, or an expression that the checker cannot type." },
    .{ .name = "canonical", .text = "run `zts normalize <file> --write` to rewrite the handler into Canonical Normal Form, or fix the flagged ZTS6xx constructs by hand." },
    .{ .name = "cost_bounded", .text = "bound the loop source: iterate a literal array / range(n) / .slice(0, k), add LIMIT n to the SQL statement, or declare maxItems on the validated schema field." },
};

const suggestion_names = blk: {
    var names: [suggestion_rows.len][]const u8 = undefined;
    for (suggestion_rows, 0..) |row, index| names[index] = row.name;
    break :blk names;
};

const no_suggestion = HandlerProperties.exclusions(
    &.{ "no_secret_leakage", "no_credential_leakage", "input_validated", "pii_contained", "injection_safe" },
    "not a cause-only spec: the counterexample witness explains the failure",
) ++ HandlerProperties.exclusions(
    &.{ "has_egress", "max_io_depth", "post_only" },
    "not a spec name, so no diagnostic asks for a suggestion",
);

comptime {
    if (HandlerProperties.namesCoverageProblem("spec_discharge.suggestion_rows", &suggestion_names, &no_suggestion)) |problem| @compileError(problem);
}

/// The remedy for a response that a branch on a varying value selects. The branch is no read
/// that the author can remove, so the text names the kinds of source and the two ways out.
pub const branch_suggestion = "the response is reached through a branch on a value that varies between requests, such as a clock, random, network, rate-limit, cache, or token read: declare a capsule without `deterministic` and `idempotent`, or move the varying read so that no branch on it precedes the return of the response.";

/// The remedy for an export cause when only static text is available, such as in the
/// live-reload preview. `deterministicSuggestion` names the export instead.
pub const export_suggestion = "remove the varying read from the response path, or declare a capsule without `deterministic` and `idempotent`.";

/// The remedy for a failed `deterministic`, by the cause that the builder or the flow pass
/// recorded. A branch cause names the branch, a module export names the call, and a builtin
/// read or no cause keeps the row text. Caller owns the result.
fn deterministicSuggestion(allocator: std.mem.Allocator, cause: ?PropertyCause) std.mem.Allocator.Error![]u8 {
    const found = cause orelse return allocator.dupe(u8, suggestionFor("deterministic") orelse "");
    return switch (contract_types.deterministicCauseKind(found.snippet)) {
        .branch => allocator.dupe(u8, branch_suggestion),
        .builtin_read => allocator.dupe(u8, suggestionFor("deterministic") orelse ""),
        .module_export => allocator.print("remove `{s}` from the response path, or declare a capsule without `deterministic` and `idempotent`.", .{found.snippet}),
    };
}

/// The remedy for a path cause of a failed `fault_covered`.
pub const fault_path_suggestion = "read the result before this response, and answer a failure with a literal non-2xx status.";

/// The remedy for a failed `fault_covered`. A path cause names the path by its
/// line; an unseen call or no cause keeps the row text. Caller owns the result.
fn faultCoveredSuggestion(allocator: std.mem.Allocator, cause: ?PropertyCause) std.mem.Allocator.Error![]u8 {
    const row = suggestionFor("fault_covered") orelse "";
    const found = cause orelse return allocator.dupe(u8, row);
    return switch (contract_types.faultCauseKind(found.snippet)) {
        .unseen_call => allocator.dupe(u8, row),
        .path => causeText(allocator, found, ": " ++ fault_path_suggestion),
    };
}

/// The snippet of `cause` and `tail`, after the line when the cause has one.
/// Caller owns the result.
fn causeText(allocator: std.mem.Allocator, cause: PropertyCause, comptime tail: []const u8) std.mem.Allocator.Error![]u8 {
    if (cause.line == 0) return allocator.print("{s}" ++ tail, .{cause.snippet});
    return allocator.print("line {d}: {s}" ++ tail, .{ cause.line, cause.snippet });
}

/// The remedy for a failed `authenticated`: the reason that the path reader
/// recorded, with its line. Caller owns the result.
fn authenticatedSuggestion(allocator: std.mem.Allocator, cause: ?PropertyCause) std.mem.Allocator.Error![]u8 {
    const found = cause orelse return allocator.dupe(u8, suggestionFor("authenticated") orelse "");
    return causeText(allocator, found, ".");
}

/// Per-property HUD suggestion strings. Mandatory for cause-only specs so
/// the proof card never renders an anemic single-line failure.
pub fn suggestionFor(name: []const u8) ?[]const u8 {
    for (suggestion_rows) |row| {
        if (std.mem.eql(u8, name, row.name)) return row.text;
    }
    return null;
}

/// The earlier of two write nodes in source order. A node with no line loses
/// to a node with one. The one definition lives with the write-reach closure.
pub const earlierWrite = effect_inference.earlierWrite;

/// The ZTS500 suggestion for a `no_secret_leakage` that a cause explains: data of unknown origin,
/// or code that the flow analysis cannot follow.
const unknown_origin_suggestion = "the check cannot prove that no secret leaves the handler: change the code at the named line. A deploy requires `no_secret_leakage`, also when the capsule does not name it.";

/// The remedy for a property that a write to module state removed.
pub const state_write_remedy = "copy the value into a local before the write, or move the state to zttp:cache";

/// The ZTS500 suggestion for a property that the write at `line` removed.
/// Caller frees.
pub fn stateWriteSuggestion(allocator: std.mem.Allocator, line: u32) ![]u8 {
    return allocator.print("line {d} writes module state: " ++ state_write_remedy ++ ".", .{line});
}

/// The ZTS500 suggestion for a property that a write in the imported file
/// `file` removed. The author cannot copy a value into a local in a file that
/// the handler does not own, so the text states the rule and two remedies. The
/// cause is the first write only, and each write has its ZTS310 row, so the
/// remedy names every write.
/// Caller frees.
pub fn dependencyWriteSuggestion(allocator: std.mem.Allocator, file: []const u8, line: u32, name: []const u8) ![]u8 {
    return allocator.print("`{s}` line {d} writes module state, and a module-state write in any imported file removes `{s}`: remove every write to module state that a ZTS310 row names, or remove `{s}` from the capsule.", .{ file, line, name, name });
}

/// The ZTS606 suggestion for a helper that reaches the write at `line`.
/// Caller frees.
pub fn stateWriteHelperSuggestion(allocator: std.mem.Allocator, function: []const u8, line: u32) ![]u8 {
    return allocator.print("`{s}` reaches a write to module state at line {d}: " ++ state_write_remedy ++ ".", .{ function, line });
}

/// The ZTS606 suggestion for a helper that breaks `property` of the default
/// profile, with no write to module state as the cause. Caller frees.
///
/// The authored text tells the author to annotate the helper or to inline it.
/// Under the default profile that advice fails. Inlining the helper moves the
/// break into the handler, and the ZTS500 row of the handler then names the
/// same property. The handler returns no capsule, so the way out is the narrow
/// capsule that the ZTS500 row suggests, or a helper that holds `property`.
pub fn defaultProfileHelperSuggestion(allocator: std.mem.Allocator, property: []const u8, function: []const u8) ![]u8 {
    return allocator.print(
        "the handler returns no Proof<T, P> capsule, so the default profile demands `{s}`, and `{s}` breaks it: declare the narrow Proof<T, P> capsule that the handler's ZTS500 row suggests, or make `{s}` hold `{s}` and annotate it with `Proof<T, \"{s}\">`.",
        .{ property, function, function, property, property },
    );
}

/// The ZTS606 suggestion for a helper that reaches the write at `line`, under
/// the default profile. Caller frees.
///
/// This text differs from `stateWriteHelperSuggestion` for two reasons. The
/// handler returns no capsule, so the way out is the narrow capsule that its
/// ZTS500 row suggests. The remedy "move the state to zttp:cache" is also
/// missing: under the default profile a `zttp:cache` import gives ZTS501 for
/// `read_only`, so that move does not clear the error. Inlining the helper is
/// missing too, because it moves the break into the handler.
pub fn defaultProfileStateWriteHelperSuggestion(allocator: std.mem.Allocator, property: []const u8, function: []const u8, line: u32) ![]u8 {
    return allocator.print(
        "the handler returns no Proof<T, P> capsule, so the default profile demands `{s}`, and `{s}` reaches a write to module state at line {d}: declare the narrow Proof<T, P> capsule that the handler's ZTS500 row suggests, or copy the value into a local before the write.",
        .{ property, function, line },
    );
}

/// The helper whose row carries a writer of module state from another file.
/// Both fields are borrowed; only `dischargeCapsule` reads them.
pub const ImportedWriterCause = struct {
    /// The helper that cannot prove `read_only`.
    function: []const u8,
    /// The first import through which the helper reached the writer. Null when
    /// the helper reached it through a local function.
    import: ?effect_inference.ImportedWriter = null,
};

/// The ZTS500 suggestion for a `read_only` capsule that a writer of module
/// state in another file removed. Caller frees.
pub fn importedWriterSuggestion(allocator: std.mem.Allocator, cause: ImportedWriterCause) ![]u8 {
    const writer = cause.import orelse return allocator.print(
        "`{s}` reaches a function in another file that writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching the writer.",
        .{cause.function},
    );
    return allocator.print(
        "`{s}` reaches `{s}` from `{s}`, which writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching `{s}`.",
        .{ cause.function, writer.name, writer.module, writer.name },
    );
}

/// ZTS501 suggestion: actionable copy for `read_only` colliding with a
/// stateful module import. The current check is import-level, so keeping the
/// same module specifier will continue to fail even if only read functions are
/// used.
pub fn suggestionForIncompatible(spec_name: []const u8, module: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, spec_name, "read_only")) {
        for (read_only_conflicts) |conflict| {
            if (std.mem.eql(u8, module, conflict.module)) return conflict.suggestion;
        }
    }
    return null;
}

/// v1 spec names, derived from `v1_specs` so the two cannot drift.
pub const v1_spec_names = blk: {
    var names: [v1_specs.len][]const u8 = undefined;
    for (v1_specs, 0..) |s, i| names[i] = s.name;
    break :blk names;
};

/// The names that a handler with no `Proof<T, P>` capsule must hold.
pub const default_spec_names = blk: {
    var names: []const []const u8 = &.{};
    for (v1_specs) |s| {
        if (!s.opt_in) names = names ++ .{s.name};
    }
    break :blk names[0..names.len].*;
};

/// Nearest-match suggestion: when `name` is within Levenshtein distance 2 of
/// a candidate, return an owned `did you mean ...` string, else an owned copy of `fallback`. The
/// distance-2 cap keeps further misses from being more noise than signal.
fn nearestSuggestion(
    allocator: std.mem.Allocator,
    name: []const u8,
    candidates: []const []const u8,
    fallback: []const u8,
) !?[]const u8 {
    var best_name: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    for (candidates) |cand| {
        const d = levenshtein(name, cand);
        if (d < best_dist) {
            best_dist = d;
            best_name = cand;
        }
    }
    if (best_name == null or best_dist > 2) return try allocator.dupe(u8, fallback);
    return try allocator.print("did you mean `{s}`?", .{best_name.?});
}

/// ZTS502 suggestion for an unknown handler spec name. Caller frees.
pub fn suggestionForUnknown(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    return nearestSuggestion(allocator, name, &v1_spec_names, "Name one of the supported handler properties.");
}

/// Iterative Levenshtein distance with a single row buffer. Bounded
/// O(len(a) * len(b)) time and O(min(len(a), len(b))) auxiliary stack.
fn levenshtein(a: []const u8, b: []const u8) usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;
    // Keep the shorter on the columns to bound the stack buffer.
    const short = if (a.len <= b.len) a else b;
    const long = if (a.len <= b.len) b else a;

    var prev: [64]usize = undefined;
    if (short.len + 1 > prev.len) {
        // For pathologically long spec names fall back to len; the caller
        // caps at distance 2 anyway, so a saturated value just suppresses
        // the suggestion.
        return std.math.maxInt(usize);
    }
    for (0..short.len + 1) |i| prev[i] = i;

    for (long, 1..) |lc, i| {
        var prev_diag = prev[0];
        prev[0] = i;
        for (short, 1..) |sc, j| {
            const tmp = prev[j];
            const cost: usize = if (lc == sc) 0 else 1;
            prev[j] = @min(
                @min(prev[j] + 1, prev[j - 1] + 1),
                prev_diag + cost,
            );
            prev_diag = tmp;
        }
    }
    return prev[short.len];
}

/// Each module that forbids `read_only` at the import level, with its ZTS501
/// suggestion.
const read_only_conflicts = [_]struct { module: []const u8, suggestion: []const u8 }{
    .{
        .module = "zttp:cache",
        .suggestion = "drop `read_only` from your proof-property set, or remove the zttp:cache import from this handler.",
    },
    .{
        .module = "zttp:sql",
        .suggestion = "drop `read_only` from your proof-property set, or remove the zttp:sql import from this handler.",
    },
};

/// True when any imported module forbids the `read_only` property at the import
/// level (the same set ZTS501 keys on). Used to keep the ZTS500 suggestion from
/// recommending a property the import would then reject, and by the edit-simulate
/// HUD to show the agent read_only as not-declarable for such handlers.
pub fn readOnlyForbiddenByImport(modules: []const []const u8) bool {
    for (read_only_conflicts) |conflict| {
        if (containsString(modules, conflict.module)) return true;
    }
    return false;
}

/// Compute the set of diagnostics for a handler given its declared specs,
/// classified properties, and imported modules. The caller owns the
/// returned ArrayList and is responsible for calling `SpecDiagnostic.deinit`
/// on each entry before deinit-ing the list.
pub fn dischargeSpecs(
    allocator: std.mem.Allocator,
    declared: []const []const u8,
    properties: ?HandlerProperties,
    modules: []const []const u8,
    /// True when `declared` is the implicit default profile (the handler
    /// declared no `Proof<T, P>`). Every emitted ZTS500/ZTS501 then carries the
    /// "declare a narrow Proof capsule" remedy instead of the per-property hint, and is
    /// flagged so downstream surfaces stop claiming a spec was "declared".
    implicit_default: bool,
    /// Per-property demotion sites from the classifier, when the build has
    /// them. Null keeps the pre-provenance behaviour for callers that discharge
    /// without a contract.
    provenance: ?contract_types.PropertyProvenance,
    /// Property names that the suggested capsule of the implicit default ZTS500
    /// must leave out: the property of each marked ZTS606 row, because a helper
    /// with no capsule breaks it, so declaring it gives ZTS606. The "it does not
    /// hold" list does not change. A caller that has no ZTS606 row yet passes an
    /// empty list.
    exclude: []const []const u8,
) !std.ArrayList(SpecDiagnostic) {
    var out: std.ArrayList(SpecDiagnostic) = .empty;
    errdefer {
        for (out.items) |*d| @constCast(d).deinit(allocator);
        out.deinit(allocator);
    }

    // For the implicit default profile, every unsatisfiable property would
    // otherwise emit its own ZTS500 - a fan-out of byte-identical diagnostics
    // (same code/line/column/message) differing only in spec_name. The agent
    // re-feeds each one to the model every retry, inflating the veto signal.
    // Instead, collect the undischarged property names here and emit a SINGLE
    // collapsed ZTS500 after the loop whose suggestion names the specific
    // undischarged set plus the minimal proof set to declare. (ZTS502 cannot fire
    // in this mode - `declared` is the full v1 name set - so unknown-name and
    // collapsed-ZTS500 do not interleave.)
    var undischarged: std.ArrayList([]const u8) = .empty;
    defer undischarged.deinit(allocator);

    for (declared) |name| {
        const spec = lookupV1(name);

        if (spec == null) {
            const spec_name = try allocator.dupe(u8, name);
            errdefer allocator.free(spec_name);
            const suggestion = try suggestionForUnknown(allocator, name);
            errdefer if (suggestion) |s| allocator.free(s);
            try out.append(allocator, .{
                .kind = .unknown_name,
                .spec_name = spec_name,
                .suggestion = suggestion,
            });
            continue;
        }

        // ZTS501: read_only contradicts zttp:cache or zttp:sql imports.
        // Other v1 specs do not have hard import-level contradictions in v1.
        // When ZTS501 fires for a spec, skip ZTS500 for the same name -
        // the contradiction is the actionable error and the agent should
        // not try to repair the property until the import or the spec is
        // resolved.
        var emitted_incompat = false;
        if (spec.?.field == .read_only) {
            for (read_only_conflicts) |conflict| {
                const module_name = conflict.module;
                if (containsString(modules, module_name)) {
                    const spec_name = try allocator.dupe(u8, name);
                    errdefer allocator.free(spec_name);
                    const owned_module = try allocator.dupe(u8, module_name);
                    errdefer allocator.free(owned_module);
                    // The cache/sql contradiction is the real cause here, so
                    // the per-import remedy is accurate even under the implicit
                    // default profile.
                    const suggestion = if (suggestionForIncompatible(name, module_name)) |s|
                        try allocator.dupe(u8, s)
                    else
                        null;
                    errdefer if (suggestion) |s| allocator.free(s);
                    try out.append(allocator, .{
                        .kind = .incompatible_with_import,
                        .spec_name = spec_name,
                        .incompatible_module = owned_module,
                        .suggestion = suggestion,
                        .implicit_default = implicit_default,
                    });
                    emitted_incompat = true;
                    break;
                }
            }
        }
        if (emitted_incompat) continue;

        // ZTS500: discharge against the classified property, only if the
        // properties block is present (build-time classifier ran). When
        // properties is null we record a "not_discharged" with no cause -
        // that is still actionable: it tells the user the classifier did
        // not run for this build.
        const undischarged_here = blk: {
            const props = properties orelse break :blk true;
            break :blk !spec.?.field.lookup(props);
        };
        if (!undischarged_here) continue;

        if (implicit_default) {
            // Defer to the single collapsed diagnostic below.
            try undischarged.append(allocator, spec.?.name);
        } else {
            try appendNotDischarged(allocator, &out, name, provenance);
        }
    }

    // Emit the one collapsed ZTS500 for the implicit default profile. Its
    // spec_name carries the joined undischarged set so the JSON surface lists
    // the real properties, and its suggestion names them plus the minimal proof set.
    if (implicit_default and undischarged.items.len > 0) {
        const spec_name = try std.mem.join(allocator, ", ", undischarged.items);
        errdefer allocator.free(spec_name);
        const suggestion = try implicitDefaultSuggestion(allocator, properties, modules, undischarged.items, provenance, exclude);
        errdefer allocator.free(suggestion);
        try out.append(allocator, .{
            .kind = .not_discharged,
            .spec_name = spec_name,
            .suggestion = suggestion,
            .implicit_default = true,
        });
    }

    return out;
}

/// Append a per-spec ZTS500 for an explicitly declared Proof capsule that the handler
/// proof did not discharge. The implicit-default profile does not use this -
/// it accumulates undischarged names and emits one collapsed diagnostic.
fn appendNotDischarged(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(SpecDiagnostic),
    name: []const u8,
    provenance: ?contract_types.PropertyProvenance,
) !void {
    const spec_name = try allocator.dupe(u8, name);
    errdefer allocator.free(spec_name);
    // A write to module state that removed this property replaces the
    // generic text. A recorded cause of another kind keeps its own text.
    const write_cause = if (provenance) |p| p.stateWriteCauseFor(name) else null;
    const own_cause = if (provenance) |p| p.causeFor(name) else null;
    const suggestion = if (write_cause) |cause|
        (if (cause.file) |file|
            try dependencyWriteSuggestion(allocator, file, cause.line, name)
        else
            try stateWriteSuggestion(allocator, cause.line))
    else if (std.mem.eql(u8, name, "deterministic"))
        try deterministicSuggestion(allocator, own_cause)
    else if (std.mem.eql(u8, name, "fault_covered"))
        try faultCoveredSuggestion(allocator, own_cause)
    else if (std.mem.eql(u8, name, "authenticated"))
        try authenticatedSuggestion(allocator, own_cause)
    else if (std.mem.eql(u8, name, "no_secret_leakage") and own_cause != null)
        // A leaked secret has no cause here: its ZTS400 row carries the remedy.
        try allocator.dupe(u8, unknown_origin_suggestion)
    else if (suggestionFor(name)) |s|
        try allocator.dupe(u8, s)
    else
        null;
    errdefer if (suggestion) |s| allocator.free(s);
    // The diagnostic owns the file of its cause; the provenance borrows it.
    const cause: ?PropertyCause = if (own_cause orelse write_cause) |c| try c.cloneOwned(allocator) else null;
    errdefer if (cause) |c| {
        if (c.file) |f| allocator.free(f);
    };
    try out.append(allocator, .{
        .kind = .not_discharged,
        .spec_name = spec_name,
        .suggestion = suggestion,
        // The site that demoted this property, when the classifier recorded
        // one. `SpecDiagnostic.cause` has existed since the type was written
        // and nothing ever set it, so the exact line that broke a proof was
        // computed and then dropped one struct short of every reader.
        .cause = cause,
        .implicit_default = false,
    });
}

/// Build the actionable remedy shown for the single collapsed ZTS500 emitted
/// when the handler declares no `Proof<T, P>` (the IMPLICIT default profile).
/// Data-driven from `undischarged`, the exact set of default-profile properties
/// this handler does NOT hold: it names those properties, then offers the
/// minimal proof set to declare - the default-profile properties the handler DOES
/// hold. Caller owns the result.
fn implicitDefaultSuggestion(
    allocator: std.mem.Allocator,
    properties: ?HandlerProperties,
    modules: []const []const u8,
    undischarged: []const []const u8,
    provenance: ?contract_types.PropertyProvenance,
    exclude: []const []const u8,
) ![]u8 {
    // The properties the handler still holds form the minimal proof set the author
    // can declare and have pass immediately. Read them straight off the
    // classified `properties` so we never recommend one the handler fails.
    // Without classified properties, fall back to the v1 profile minus the
    // undischarged set.
    const read_only_forbidden = readOnlyForbiddenByImport(modules);
    var holds: std.ArrayList(u8) = .empty;
    defer holds.deinit(allocator);
    var holds_count: usize = 0;
    for (default_spec_names) |cn| {
        // Never suggest a property an imported module forbids at the import
        // level. The classifier marks read_only true for a SQL SELECT (it does
        // not write), but a zttp:sql / zttp:cache import means declaring
        // read_only trips ZTS501 - the exact contradiction (ZTS500 says "add
        // read_only", ZTS501 says "drop it") this suggestion must not create.
        if (read_only_forbidden and std.mem.eql(u8, cn, "read_only")) continue;
        // A name in `exclude` is broken by a helper with no capsule.
        if (containsString(exclude, cn)) continue;
        const cn_holds = if (properties) |props| blk: {
            const spec = lookupV1(cn) orelse break :blk false;
            break :blk spec.field.lookup(props);
        } else !containsString(undischarged, cn);
        if (!cn_holds) continue;
        if (holds_count > 0) try holds.appendSlice(allocator, " | ");
        try holds.appendSlice(allocator, "\"");
        try holds.appendSlice(allocator, cn);
        try holds.appendSlice(allocator, "\"");
        holds_count += 1;
    }
    if (holds_count == 0) try holds.appendSlice(allocator, "\"injection_safe\"");

    // The undischarged properties, named so the author sees exactly what the
    // default profile demanded that this handler cannot prove.
    const missing = try std.mem.join(allocator, ", ", undischarged);
    defer allocator.free(missing);

    const base = try allocator.print("this handler returns no Proof<T, P> capsule, so the compiler must prove the full " ++
        "default profile, but it does not hold: {s}. Return a narrow Proof capsule " ++
        "with only the properties it holds, e.g. " ++
        "`function handler(req: Request): Proof<Response, {s}>`.", .{ missing, holds.items });
    errdefer allocator.free(base);

    // The names that a write to module state removed. Their remedy is not to
    // drop them from the proof set but to remove the write.
    const p = provenance orelse return base;
    var write_line: u32 = 0;
    var write_file: ?[]const u8 = null;
    var removed: std.ArrayList(u8) = .empty;
    defer removed.deinit(allocator);
    for (undischarged) |name| {
        const cause = p.stateWriteCauseFor(name) orelse continue;
        write_line = cause.line;
        write_file = cause.file;
        if (removed.items.len > 0) try removed.appendSlice(allocator, ", ");
        try removed.appendSlice(allocator, name);
    }
    if (removed.items.len == 0) return base;
    const joined = if (write_file) |file|
        try allocator.print("{s} The write to module state at `{s}` line {d} removes {s}. To keep them, remove every write to module state that a ZTS310 row names.", .{ base, file, write_line, removed.items })
    else
        try allocator.print("{s} The write to module state at line {d} removes {s}. To keep them, " ++ state_write_remedy ++ ".", .{ base, write_line, removed.items });
    allocator.free(base);
    return joined;
}

fn lookupV1(name: []const u8) ?V1Spec {
    for (v1_specs) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Proof-capsule discharge
//
// Function-level proof capsules (`Proof<T, S>`) discharge a smaller property
// set than handler `Proof<T, P>`: the four keystone properties whose facts come
// from per-function effect inference and path-return analysis. Capsule
// discharge reuses the SpecDiagnostic shape (ZTS500 / ZTS502) so helper
// failures flow through the same diagnostic channel as handler proof failures.
// ZTS501 (import contradiction) has no capsule analogue: the per-function
// EffectRow knows precisely whether a helper writes, so the coarse
// import-level heuristic is unnecessary.
// ---------------------------------------------------------------------------

/// The v1 capsule property set. A keystone-scoped subset; flow properties
/// (no_secret_leakage, injection_safe, ...) join in a later slice.
pub const CapsuleProperty = enum {
    total,
    pure,
    read_only,
    deterministic,

    pub fn fromName(name: []const u8) ?CapsuleProperty {
        return std.meta.stringToEnum(CapsuleProperty, name);
    }
};

/// Capsule property names, derived from the enum so the two cannot drift.
pub const capsule_property_names = blk: {
    const fields = @typeInfo(CapsuleProperty).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |f, i| names[i] = f;
    break :blk names;
};

/// Facts the compiler proved about one function, used to discharge its
/// declared capsule. A function that reaches a recursive function is unproven
/// for `total` only: termination is what a recursive fixed point leaves open,
/// while the effect row behind the other three properties converges over the
/// cycle.
pub const CapsuleFacts = struct {
    total: bool = false,
    pure: bool = false,
    read_only: bool = false,
    deterministic: bool = false,
    /// The function is recursive, or a call from it leads to a recursive one.
    recursive: bool = false,
    /// The row these facts came from is a lower bound: the function calls
    /// through a value the compiler could not resolve. Every field above is
    /// then a claim about the part of the function that was analysed, not
    /// about the function, so no property is proven.
    lower_bound: bool = false,
    /// A function value in this function's module, or in a sibling module it
    /// reaches, sits outside the positions the call graph covers. A call
    /// through it has no edge, so recursion through it leaves no cycle and the
    /// `recursive` flag above is silent. `total` is refused; the effect row
    /// still charges the value, so the other properties are unaffected.
    function_value_escape: bool = false,
    /// Where the escape sits in this function's own module. Null when the
    /// escape comes from a sibling module. Borrowed from the effect facts, so
    /// only `dischargeCapsule` reads it; a stored capsule holds null.
    escape_site: ?effect_inference.FunctionValueEscape = null,
    /// The first write to module state in the entry module that this function
    /// reaches, directly or through a callee. Null when no such write has a
    /// line there. The snippet is a static string.
    state_write: ?PropertyCause = null,
    /// The properties above that the write cleared: each was proven by the
    /// effect row and the write removed it.
    state_write_removed: std.EnumSet(CapsuleProperty) = .empty,
    /// Set when the effect row carries `writes_module_state`: the helper reaches
    /// a writer of module state in another file. Borrowed, like `escape_site`,
    /// so a stored capsule holds null.
    imported_state_writer: ?ImportedWriterCause = null,

    /// The write that removed `prop`, or null when another cause refused it.
    /// A lower-bound row refuses every property for its own reason.
    pub fn writeCauseFor(self: CapsuleFacts, prop: CapsuleProperty) ?PropertyCause {
        if (self.lower_bound) return null;
        if (!self.state_write_removed.contains(prop)) return null;
        return self.state_write;
    }

    pub fn holds(self: CapsuleFacts, prop: CapsuleProperty) bool {
        // A lower-bound row under-reports every field it carries, so no
        // property may be read off it at all.
        if (self.lower_bound) return false;
        // An escaped function value hides calls from the termination check.
        if (self.function_value_escape and prop == .total) return false;
        // Recursion refuses `total` and nothing else. The deferral cited spec
        // 5.6, which is about totality and cost, but the guard was written
        // across every property. `pure`, `read_only` and `deterministic` need
        // no termination argument: they are read off the effect row, and
        // `effect_inference.propagate` is a monotone join to a fixed point, so
        // a cycle converges to the join over the whole cycle rather than
        // stopping short of it. A non-converged pass is the one case that
        // would under-report, and it now marks every row `lower_bound` above.
        if (self.recursive and prop == .total) return false;
        return switch (prop) {
            .total => self.total,
            .pure => self.pure,
            .read_only => self.read_only,
            .deterministic => self.deterministic,
        };
    }
};

fn capsuleSuggestionFor(prop: CapsuleProperty) []const u8 {
    return switch (prop) {
        .total => "return a value on every path so the capsule's `total` property holds.",
        .pure => "remove module calls and clock or RNG reads so the helper stays pure.",
        .read_only => "remove writing module calls (zttp:cache / zttp:sql) and egress from the helper.",
        .deterministic => "remove the clock or RNG read (Date.now, Math.random, performance.now) from the helper.",
    };
}

const lower_bound_capsule_suggestion =
    "this function calls through a value whose body the compiler cannot see, so no property " ++
    "can be proved about it; call the helper by name instead.";

const recursive_capsule_suggestion =
    "a recursive function has no termination proof, and this function is one or calls one, so its " ++
    "`total` property cannot be discharged; " ++
    "inline or remove the recursion, or drop `total` from the capsule.";

/// The `total` refusal for an escaped function value. It names the first
/// escaping site, so the author sees which value to remove. Caller frees.
fn escapeSuggestion(
    allocator: std.mem.Allocator,
    site: ?effect_inference.FunctionValueEscape,
) ![]const u8 {
    const found = site orelse return allocator.dupe(
        u8,
        "a function value escapes in a module this function uses, so the compiler cannot follow " ++
            "every call and `total` cannot be discharged; call helpers by name in that module, " ++
            "or drop `total` from the capsule.",
    );
    return allocator.print("{s} at line {d}, column {d} {s}, so the compiler cannot follow every " ++
        "call in this module and `total` cannot be discharged for any function in it; " ++
        "call helpers by name and pass no function as a value, or drop `total` from the capsule.", .{ found.name, found.line, found.column, found.reason() });
}

/// ZTS502 suggestion for an unknown capsule property name. Caller frees.
fn suggestionForUnknownCapsule(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    for (v1_spec_names) |handler_name| {
        if (!std.mem.eql(u8, name, handler_name)) continue;
        return try allocator.print("`{s}` is a property of a handler, not of a helper function. Name it in the handler's `Proof`.", .{name});
    }
    return nearestSuggestion(allocator, name, &capsule_property_names, "Name one of the supported helper properties.");
}

/// The imported-writer cause when it is the only reason `prop` fails: the
/// effect row proved `read_only` and the imported writer removed it, with no
/// lower bound. A lower-bound row refuses every property for its own reason.
fn importedWriterRemoved(facts: CapsuleFacts, prop: CapsuleProperty) ?ImportedWriterCause {
    if (prop != .read_only or facts.lower_bound) return null;
    if (!facts.state_write_removed.contains(prop)) return null;
    return facts.imported_state_writer;
}

/// Discharge a helper's declared capsule properties against the facts the
/// compiler proved about it. Emits ZTS500 (not discharged) and ZTS502
/// (unknown name). The caller owns the returned list and must call
/// `SpecDiagnostic.deinit` on each entry before deinit-ing the list.
pub fn dischargeCapsule(
    allocator: std.mem.Allocator,
    declared: []const []const u8,
    facts: CapsuleFacts,
) !std.ArrayList(SpecDiagnostic) {
    var out: std.ArrayList(SpecDiagnostic) = .empty;
    errdefer {
        for (out.items) |*d| @constCast(d).deinit(allocator);
        out.deinit(allocator);
    }

    for (declared) |name| {
        const prop = CapsuleProperty.fromName(name) orelse {
            const spec_name = try allocator.dupe(u8, name);
            errdefer allocator.free(spec_name);
            const suggestion = try suggestionForUnknownCapsule(allocator, name);
            errdefer if (suggestion) |s| allocator.free(s);
            try out.append(allocator, .{
                .kind = .unknown_name,
                .spec_name = spec_name,
                .suggestion = suggestion,
            });
            continue;
        };

        if (facts.holds(prop)) continue;

        const spec_name = try allocator.dupe(u8, name);
        errdefer allocator.free(spec_name);
        // Recursion now explains a `total` refusal only. Reaching for it on a
        // `pure` refusal would tell an author to remove recursion when the
        // real cause is a module call, which is a wrong repair, not just a
        // vague one.
        const write_cause = facts.writeCauseFor(prop);
        const suggestion = if (write_cause) |cause|
            try stateWriteSuggestion(allocator, cause.line)
        else if (facts.function_value_escape and prop == .total and !facts.recursive)
            try escapeSuggestion(allocator, facts.escape_site)
        else if (importedWriterRemoved(facts, prop)) |cause|
            try importedWriterSuggestion(allocator, cause)
        else blk: {
            const text = if (facts.recursive and prop == .total)
                recursive_capsule_suggestion
            else if (facts.lower_bound)
                lower_bound_capsule_suggestion
            else
                capsuleSuggestionFor(prop);
            break :blk try allocator.dupe(u8, text);
        };
        errdefer allocator.free(suggestion);
        // The diagnostic owns the file of its cause; the facts borrow it.
        const cause: ?PropertyCause = if (write_cause) |c| try c.cloneOwned(allocator) else null;
        errdefer if (cause) |c| {
            if (c.file) |f| allocator.free(f);
        };
        try out.append(allocator, .{
            .kind = .not_discharged,
            .spec_name = spec_name,
            .suggestion = suggestion,
            .cause = cause,
        });
    }

    return out;
}

// ---------------------------------------------------------------------------
// Effects-capsule discharge
//
// Function-level capability capsules (`Effects<T, S>`) declare a ceiling on
// the inferred effect row: the function may reach at most the capabilities in
// `S`. Discharge is the inverse direction of `Proof` / `Spec`. A proof
// property is checked `declared => proven`; an effect ceiling is checked
// `inferred is a subset of declared`. Reaching a capability outside the
// ceiling is an error (ZTS503); naming an unknown capability is an error
// (ZTS504); naming a capability the function never reaches is a warning
// (ZTS505).
// ---------------------------------------------------------------------------

/// Capability vocabulary for `Effects<...>`: the exact `ModuleCapability`
/// enum field names, derived so the two cannot drift.
pub const effect_capability_names = blk: {
    const fields = @typeInfo(module_binding.ModuleCapability).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |f, i| names[i] = f;
    break :blk names;
};

/// The inferred capability set type, shared with effect_inference.
pub const CapabilitySet = std.EnumSet(module_binding.ModuleCapability);

/// ZTS504 suggestion for an unknown capability name. Caller frees.
pub fn suggestionForUnknownCapability(allocator: std.mem.Allocator, name: []const u8) !?[]const u8 {
    return nearestSuggestion(allocator, name, &effect_capability_names, "Name a capability that a zttp module declares.");
}

/// Discharge a function's declared `Effects<...>` ceiling against the
/// capability set effect inference computed for it. Emits ZTS503 (a reached
/// capability is outside the ceiling), ZTS504 (unknown capability name), and
/// ZTS505 (a declared capability is never reached). The caller owns the
/// returned list and must `deinit` each entry before deinit-ing the list.
pub fn dischargeEffects(
    allocator: std.mem.Allocator,
    declared: []const []const u8,
    inferred: CapabilitySet,
    ceiling_not_literal: bool,
    inferred_is_lower_bound: bool,
) !std.ArrayList(SpecDiagnostic) {
    var out: std.ArrayList(SpecDiagnostic) = .empty;
    errdefer {
        for (out.items) |*d| @constCast(d).deinit(allocator);
        out.deinit(allocator);
    }

    // ZTS512: `inferred` is a lower bound, so `inferred subset-of declared`
    // proves nothing - the capabilities behind the unresolvable call are not
    // in the set being tested. Only report when the author declared a ceiling;
    // an unannotated function claims nothing and owes nothing.
    if (inferred_is_lower_bound and (declared.len > 0 or ceiling_not_literal)) {
        const spec_name = try allocator.dupe(u8, "Effects");
        errdefer allocator.free(spec_name);
        const suggestion = try allocator.dupe(
            u8,
            "this function calls through a value whose body the compiler cannot see, so the " ++
                "capabilities it reaches are unknown. Call the helper by name, or drop the " ++
                "`Effects<...>` declaration this call cannot support.",
        );
        errdefer allocator.free(suggestion);
        try out.append(allocator, .{
            .kind = .effect_row_lower_bound,
            .spec_name = spec_name,
            .suggestion = suggestion,
        });
        return out;
    }

    // ZTS511: the author wrote a ceiling the extractor cannot read as a closed
    // literal union. `declared` is then not the declared set, so discharging
    // against it would be checking a ceiling nobody wrote. Report the unread
    // ceiling and stop; the diagnostic is an error, so nothing downstream gets
    // to treat this function as having passed its capability check.
    if (ceiling_not_literal) {
        const spec_name = try allocator.dupe(u8, "Effects");
        errdefer allocator.free(spec_name);
        const suggestion = try allocator.dupe(
            u8,
            "write the capability set as string literals (`Effects<Response, \"clock\" | \"crypto\">`), " ++
                "or as an alias bound directly to such a union.",
        );
        errdefer allocator.free(suggestion);
        try out.append(allocator, .{
            .kind = .effect_ceiling_not_literal,
            .spec_name = spec_name,
            .suggestion = suggestion,
        });
        return out;
    }

    // No `Effects<...>` annotation means no declared ceiling, so no check.
    // The capsule is opt-in: a function the author never annotated must not
    // be flagged for the capabilities it reaches.
    if (declared.len == 0) return out;

    // Parse the declared ceiling. An unknown name produces ZTS504 and is
    // dropped from the ceiling so it neither widens nor narrows it.
    var ceiling = CapabilitySet.empty;
    for (declared) |name| {
        const cap = std.meta.stringToEnum(module_binding.ModuleCapability, name) orelse {
            const spec_name = try allocator.dupe(u8, name);
            errdefer allocator.free(spec_name);
            const suggestion = try nearestSuggestion(allocator, name, &effect_capability_names, "Name a capability that a zttp module declares.");
            errdefer if (suggestion) |s| allocator.free(s);
            try out.append(allocator, .{
                .kind = .effect_unknown_capability,
                .spec_name = spec_name,
                .suggestion = suggestion,
            });
            continue;
        };
        ceiling.insert(cap);
    }

    // ZTS503: every inferred capability must be inside the ceiling.
    var inferred_it = inferred.iterator();
    while (inferred_it.next()) |cap| {
        if (ceiling.contains(cap)) continue;
        const spec_name = try allocator.dupe(u8, @tagName(cap));
        errdefer allocator.free(spec_name);
        const suggestion = try allocator.print("add `{s}` to the Effects<...> ceiling, or remove the call that reaches it.", .{@tagName(cap)});
        errdefer allocator.free(suggestion);
        try out.append(allocator, .{
            .kind = .effect_undeclared,
            .spec_name = spec_name,
            .suggestion = suggestion,
        });
    }

    // ZTS505 (warning): a declared capability the function never reaches.
    for (declared) |name| {
        const cap = std.meta.stringToEnum(module_binding.ModuleCapability, name) orelse continue;
        if (inferred.contains(cap)) continue;
        const spec_name = try allocator.dupe(u8, name);
        errdefer allocator.free(spec_name);
        const suggestion = try allocator.dupe(
            u8,
            "the function never reaches this capability; remove it to tighten the ceiling.",
        );
        errdefer allocator.free(suggestion);
        try out.append(allocator, .{
            .kind = .effect_over_declared,
            .spec_name = spec_name,
            .suggestion = suggestion,
        });
    }

    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "dischargeSpecs all-discharged returns empty" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        .idempotent = true,
        .state_isolated = true,
        .fault_covered = true,
        .injection_safe = true,
        // remaining flow-derived defaults stay at their optimistic true.
    };
    const declared: [3][]const u8 = .{ "idempotent", "deterministic", "state_isolated" };
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "dischargeSpecs unmet idempotent emits ZTS401 not_discharged" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = false, // intentionally unmet
        .has_egress = false,
        .idempotent = false,
        .state_isolated = true,
        .fault_covered = true,
        .injection_safe = true,
    };
    const declared: [1][]const u8 = .{"idempotent"};
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, diags.items[0].kind);
    try std.testing.expectEqualStrings("idempotent", diags.items[0].spec_name);
    try std.testing.expect(diags.items[0].suggestion != null);
}

test "dischargeSpecs read_only with cache import emits ZTS402" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = true,
        .has_egress = false,
    };
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [1][]const u8 = .{"zttp:cache"};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.incompatible_with_import, diags.items[0].kind);
    try std.testing.expectEqualStrings("read_only", diags.items[0].spec_name);
    try std.testing.expectEqualStrings("zttp:cache", diags.items[0].incompatible_module.?);
}

test "dischargeSpecs unknown name emits ZTS403" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        .idempotent = true,
        .state_isolated = true,
        .fault_covered = true,
        .injection_safe = true,
    };
    const declared: [2][]const u8 = .{ "made_up_name", "idempotent" };
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    // Only the unknown name fails; idempotent is true so no ZTS401.
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.unknown_name, diags.items[0].kind);
    try std.testing.expectEqualStrings("made_up_name", diags.items[0].spec_name);
}

test "dischargeSpecs implicit default profile gives the narrow Proof remedy" {
    const allocator = std.testing.allocator;
    // A cache-writing handler: read_only/retry_safe/idempotent/pure are false,
    // but deterministic/injection_safe/state_isolated hold.
    const props = HandlerProperties{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = true,
        .has_egress = false,
        .idempotent = false,
        .state_isolated = true,
        .fault_covered = false,
        .injection_safe = true,
    };
    const modules: [1][]const u8 = .{"zttp:cache"};

    // The implicit path passes the default set as `declared` with the flag.
    var diags = try dischargeSpecs(allocator, &default_spec_names, props, &modules, true, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    try std.testing.expect(diags.items.len > 0);
    var saw_remedy = false;
    for (diags.items) |d| {
        try std.testing.expect(d.implicit_default);
        const s = d.suggestion orelse continue;
        if (std.mem.find(u8, s, "returns no Proof<T, P> capsule") != null and
            std.mem.find(u8, s, "Proof<Response, ") != null)
        {
            saw_remedy = true;
            // The example lists held properties and never an unheld one.
            try std.testing.expect(std.mem.find(u8, s, "\"deterministic\"") != null);
            try std.testing.expect(std.mem.find(u8, s, "\"injection_safe\"") != null);
            try std.testing.expect(std.mem.find(u8, s, "\"read_only\"") == null);
            try std.testing.expect(std.mem.find(u8, s, "\"idempotent\"") == null);
        }
    }
    try std.testing.expect(saw_remedy);
}

test "dischargeSpecs implicit default omits import-forbidden read_only from the suggestion" {
    const allocator = std.testing.allocator;
    // A SQL SELECT handler: the classifier marks read_only TRUE (it does not
    // write), but the zttp:sql import forbids declaring read_only (ZTS501).
    // The ZTS500 suggestion must not list read_only, or it contradicts ZTS501 -
    // the spiral that made stateful handlers hard to land on the first draft.
    const props = HandlerProperties{
        .pure = false,
        .read_only = true, // classifier: a SELECT does not write
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        .idempotent = true,
        .state_isolated = true,
        .fault_covered = false, // forces a ZTS500 so the suggestion is emitted
        .injection_safe = true,
    };
    const modules: [1][]const u8 = .{"zttp:sql"};

    var diags = try dischargeSpecs(allocator, &default_spec_names, props, &modules, true, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    var saw_zts500 = false;
    var saw_zts501 = false;
    for (diags.items) |d| {
        switch (d.kind) {
            .not_discharged => {
                saw_zts500 = true;
                const s = d.suggestion orelse continue;
                // Omits read_only despite the classifier holding it (sql forbids it).
                try std.testing.expect(std.mem.find(u8, s, "\"read_only\"") == null);
                // Still lists properties the handler genuinely holds.
                try std.testing.expect(std.mem.find(u8, s, "\"deterministic\"") != null);
            },
            .incompatible_with_import => saw_zts501 = true,
            else => {},
        }
    }
    try std.testing.expect(saw_zts500);
    try std.testing.expect(saw_zts501); // read_only vs sql is still flagged separately
}

test "dischargeSpecs proof-less pure handler collapses to one ZTS500 naming real props" {
    // EXP-3/EXP-4 regression. A trivial pure/read-only proof-less handler holds
    // pure/read_only/deterministic and every flow default, but the derived
    // properties (idempotent, fault_covered, result_safe, optional_safe,
    // canonical) default false. The result is exactly one collapsed ZTS500,
    // not one per undischarged property, and its suggestion names the actual
    // undischarged set, not cache/sql.
    const allocator = std.testing.allocator;
    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        // idempotent/fault_covered/result_safe/optional_safe/canonical default
        // false; the flow + injection + state-isolation defaults are true.
    };
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &default_spec_names, props, &modules, true, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    // Exactly one ZTS500 (no per-property fan-out), no ZTS501/ZTS502.
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    const d = diags.items[0];
    try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, d.kind);
    try std.testing.expect(d.implicit_default);
    try std.testing.expectEqualStrings("ZTS500", d.kind.code());

    const s = d.suggestion orelse return error.MissingSuggestion;
    // Names the real undischarged properties for THIS handler.
    try std.testing.expect(std.mem.find(u8, s, "fault_covered") != null);
    try std.testing.expect(std.mem.find(u8, s, "result_safe") != null);
    try std.testing.expect(std.mem.find(u8, s, "optional_safe") != null);
    // Never the misdirecting cache/sql sentence on a handler that writes neither.
    try std.testing.expect(std.mem.find(u8, s, "cache/zttp:sql cannot hold") == null);
    // The minimal Proof capsule it offers lists held properties, not the unheld ones.
    try std.testing.expect(std.mem.find(u8, s, "Proof<Response, ") != null);
    try std.testing.expect(std.mem.find(u8, s, "\"pure\"") != null);
    try std.testing.expect(std.mem.find(u8, s, "\"fault_covered\"") == null);
}

test "dischargeEffects ceiling matching the inferred row returns empty" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    inferred.insert(.clock);
    const declared: [2][]const u8 = .{ "env", "clock" };

    var diags = try dischargeEffects(allocator, &declared, inferred, false, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "dischargeEffects reached capability outside ceiling emits ZTS503" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    inferred.insert(.crypto);
    const declared: [1][]const u8 = .{"env"};

    var diags = try dischargeEffects(allocator, &declared, inferred, false, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.effect_undeclared, diags.items[0].kind);
    try std.testing.expectEqualStrings("crypto", diags.items[0].spec_name);
}

test "dischargeEffects unknown capability name emits ZTS504" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    const declared: [2][]const u8 = .{ "env", "databse" };

    var diags = try dischargeEffects(allocator, &declared, inferred, false, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.effect_unknown_capability, diags.items[0].kind);
    try std.testing.expectEqualStrings("databse", diags.items[0].spec_name);
}

test "dischargeEffects an unreadable ceiling emits ZTS511, not silence" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.crypto);
    const declared: [0][]const u8 = .{};

    var diags = try dischargeEffects(allocator, &declared, inferred, true, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.effect_ceiling_not_literal, diags.items[0].kind);
    try std.testing.expectEqualStrings("ZTS511", diags.items[0].kind.code());
    try std.testing.expectEqual(SpecDiagnostic.Severity.err, diags.items[0].kind.severity());
}

test "dischargeEffects a lower-bound row cannot discharge a ceiling" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    const declared: [1][]const u8 = .{"env"};

    // The ceiling matches the inferred set exactly, which does not mean
    // discharged: the capabilities behind the unresolvable call
    // are absent from the set being compared.
    var diags = try dischargeEffects(allocator, &declared, inferred, false, true);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.effect_row_lower_bound, diags.items[0].kind);
    try std.testing.expectEqualStrings("ZTS512", diags.items[0].kind.code());
}

test "dischargeEffects a lower-bound row with no ceiling stays silent" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    const declared: [0][]const u8 = .{};

    // The capsule is opt-in: a function that declares nothing owes nothing,
    // even when its row is a lower bound.
    var diags = try dischargeEffects(allocator, &declared, inferred, false, true);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "capsule facts from a lower-bound row prove no property" {
    const facts: CapsuleFacts = .{
        .total = true,
        .pure = true,
        .read_only = true,
        .deterministic = true,
        .lower_bound = true,
    };
    try std.testing.expect(!facts.holds(.total));
    try std.testing.expect(!facts.holds(.pure));
    try std.testing.expect(!facts.holds(.read_only));
    try std.testing.expect(!facts.holds(.deterministic));
}

test "dischargeEffects no annotation at all stays silent" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.crypto);
    const declared: [0][]const u8 = .{};

    var diags = try dischargeEffects(allocator, &declared, inferred, false, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "dischargeEffects over-declared capability emits ZTS505 warning" {
    const allocator = std.testing.allocator;
    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    const declared: [2][]const u8 = .{ "env", "crypto" };

    var diags = try dischargeEffects(allocator, &declared, inferred, false, false);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.effect_over_declared, diags.items[0].kind);
    try std.testing.expectEqualStrings("crypto", diags.items[0].spec_name);
    try std.testing.expectEqual(SpecDiagnostic.Severity.warn, diags.items[0].kind.severity());
}

test "dischargeSpecs ZTS402 suppresses ZTS401 for the same spec" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = false,
        .read_only = false, // would otherwise trip ZTS401
        .stateless = false,
        .retry_safe = false,
        .deterministic = true,
        .has_egress = false,
    };
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [1][]const u8 = .{"zttp:cache"};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    // Only ZTS402 fires; ZTS401 is suppressed because the contradiction
    // is the actionable error and the agent should resolve that first.
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.incompatible_with_import, diags.items[0].kind);
}

test "suggestionFor covers all cause-only specs" {
    for (v1_specs) |spec| {
        if (spec.cause_only) {
            try std.testing.expect(suggestionFor(spec.name) != null);
        }
    }
}

test "dischargeSpecs recognises pure/stateless/result_safe/optional_safe" {
    // Regression guard for the v1_specs/HandlerProperties drift fix.
    // Each name below resolves to its HandlerProperties field and follows
    // the standard ZTS500 not_discharged path when the property is false.
    const allocator = std.testing.allocator;

    const props_all_false = HandlerProperties{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = false,
        .has_egress = false,
        .idempotent = false,
        .state_isolated = false,
        .fault_covered = false,
        .injection_safe = false,
        .result_safe = false,
        .optional_safe = false,
    };
    const declared: [4][]const u8 = .{ "pure", "stateless", "result_safe", "optional_safe" };
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props_all_false, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    // Four declared names, four not_discharged diagnostics — no unknown_name.
    try std.testing.expectEqual(@as(usize, 4), diags.items.len);
    for (diags.items) |d| {
        try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, d.kind);
        try std.testing.expect(d.suggestion != null);
    }
}

test "cost_bounded spec discharges against the property" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        .cost_bounded = true,
    };
    const declared: [1][]const u8 = .{"cost_bounded"};
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "undischarged cost_bounded suggestion names the discharge levers" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
        .cost_bounded = false,
    };
    const declared: [1][]const u8 = .{"cost_bounded"};
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, diags.items[0].kind);
    const suggestion = diags.items[0].suggestion orelse return error.MissingSuggestion;
    try std.testing.expect(std.mem.find(u8, suggestion, "maxItems") != null);
    try std.testing.expect(std.mem.find(u8, suggestion, "LIMIT") != null);
}

test "dischargeSpecs ZTS502 unknown name carries a nearest-match suggestion" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
    };
    // Typo of `idempotent`. Levenshtein distance 2 (transposed o-t).
    const declared: [1][]const u8 = .{"idemptoent"};
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.unknown_name, diags.items[0].kind);
    try std.testing.expect(diags.items[0].suggestion != null);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "idempotent") != null);
}

test "dischargeSpecs ZTS502 with far-off name yields the fixed suggestion" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
    };
    const declared: [1][]const u8 = .{"completely_unrelated_name"};
    const modules: [0][]const u8 = .{};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings("Name one of the supported handler properties.", diags.items[0].suggestion orelse "(null)");
}

test "dischargeSpecs ZTS501 incompatible carries an actionable suggestion" {
    const allocator = std.testing.allocator;

    const props = HandlerProperties{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = true,
        .has_egress = false,
    };
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [1][]const u8 = .{"zttp:sql"};

    var diags = try dischargeSpecs(allocator, &declared, props, &modules, false, null, &.{});
    defer {
        for (diags.items) |*d| @constCast(d).deinit(allocator);
        diags.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.incompatible_with_import, diags.items[0].kind);
    try std.testing.expect(diags.items[0].suggestion != null);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "zttp:sql") != null);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "remove") != null);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "reads") == null);
}

test "levenshtein distance basics" {
    try std.testing.expectEqual(@as(usize, 0), levenshtein("abc", "abc"));
    try std.testing.expectEqual(@as(usize, 1), levenshtein("abc", "abd"));
    try std.testing.expectEqual(@as(usize, 1), levenshtein("abc", "ab"));
    try std.testing.expectEqual(@as(usize, 3), levenshtein("", "abc"));
    try std.testing.expectEqual(@as(usize, 2), levenshtein("idemptoent", "idempotent"));
}

fn freeDiags(allocator: std.mem.Allocator, diags: *std.ArrayList(SpecDiagnostic)) void {
    for (diags.items) |*d| @constCast(d).deinit(allocator);
    diags.deinit(allocator);
}

test "dischargeCapsule all-proven returns empty" {
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{ .total = true, .pure = true, .read_only = true, .deterministic = true };
    const declared: [3][]const u8 = .{ "total", "pure", "deterministic" };
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.items.len);
}

test "dischargeCapsule unmet property emits ZTS500" {
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{ .total = true, .pure = false, .read_only = true, .deterministic = true };
    const declared: [1][]const u8 = .{"pure"};
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, diags.items[0].kind);
    try std.testing.expectEqualStrings("pure", diags.items[0].spec_name);
    try std.testing.expect(diags.items[0].suggestion != null);
}

test "dischargeCapsule unknown name emits ZTS502 with suggestion" {
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{ .total = true, .pure = true, .read_only = true, .deterministic = true };
    const declared: [1][]const u8 = .{"read_onyl"};
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.unknown_name, diags.items[0].kind);
    try std.testing.expect(diags.items[0].suggestion != null);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "read_only") != null);
}

test "dischargeCapsule recursive function fails total and nothing else" {
    // The guard must not refuse every property at a recursive fixed point: the
    // reason (spec 5.6) is about totality and cost. `pure`,
    // `read_only` and `deterministic` are read off the effect row, which
    // `effect_inference.propagate` joins to a fixed point over the cycle, so
    // they are answerable for a recursive function and were being withheld.
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{
        .total = true,
        .pure = true,
        .read_only = true,
        .deterministic = true,
        .recursive = true,
    };
    const declared: [4][]const u8 = .{ "total", "pure", "read_only", "deterministic" };
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);

    // Exactly one refusal, and it is `total`. Asserting the name rather than
    // the count alone: a run in which some other property was refused instead
    // would satisfy a bare count of 1.
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, diags.items[0].kind);
    try std.testing.expectEqualStrings("total", diags.items[0].spec_name);
    try std.testing.expect(std.mem.find(u8, diags.items[0].suggestion.?, "termination") != null);
}

test "dischargeCapsule recursion does not launder a property the row refuses" {
    // The direction that matters. Narrowing the recursive guard must not turn
    // into "recursive functions now pass": a recursive function whose row says
    // it is impure still fails `pure`, and the suggestion names the real cause
    // rather than telling the author to remove the recursion.
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{
        .total = true,
        .pure = false,
        .read_only = false,
        .deterministic = false,
        .recursive = true,
    };
    const declared: [3][]const u8 = .{ "pure", "read_only", "deterministic" };
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 3), diags.items.len);
    for (diags.items) |d| {
        try std.testing.expectEqual(SpecDiagnostic.Kind.not_discharged, d.kind);
        // The recursion suggestion is now reserved for `total`, so none of
        // these may carry it.
        try std.testing.expect(std.mem.find(u8, d.suggestion.?, "remove the recursion") == null);
    }
}

test "dischargeCapsule a lower-bound row still refuses every property" {
    // Unchanged by the narrowing above, and the reason it is safe: a row that
    // under-reports is refused wholesale, which is what a non-converged
    // propagation pass now marks itself as.
    const allocator = std.testing.allocator;
    const facts = CapsuleFacts{
        .total = true,
        .pure = true,
        .read_only = true,
        .deterministic = true,
        .recursive = true,
        .lower_bound = true,
    };
    const declared: [4][]const u8 = .{ "total", "pure", "read_only", "deterministic" };
    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);
    try std.testing.expectEqual(@as(usize, 4), diags.items.len);
}

test "an unknown spec, capsule, or capability name carries a fixed suggestion" {
    const allocator = std.testing.allocator;

    const declared_spec: [1][]const u8 = .{"banana"};
    var specs = try dischargeCapsule(allocator, &declared_spec, CapsuleFacts{});
    defer freeDiags(allocator, &specs);
    try std.testing.expectEqualStrings("Name one of the supported helper properties.", specs.items[0].suggestion orelse "(null)");

    var inferred = CapabilitySet.empty;
    inferred.insert(.env);
    const declared_cap: [1][]const u8 = .{"teleport"};
    var effects = try dischargeEffects(allocator, &declared_cap, inferred, false, false);
    defer freeDiags(allocator, &effects);
    try std.testing.expectEqualStrings("Name a capability that a zttp module declares.", effects.items[0].suggestion orelse "(null)");
}

// A write to module state in the imported file `dep.ts`, and the same write in
// the file of the diagnostic's site (a cause with no file).
const dep_write = PropertyCause{ .line = 4, .column = 12, .snippet = contract_types.state_write_snippet, .file = "dep.ts" };
const site_write = PropertyCause{ .line = 4, .column = 12, .snippet = contract_types.state_write_snippet };

// The declared set in the order CHECK sorts it.
const shared_state_names = [_][]const u8{ "deterministic", "idempotent", "pure", "read_only", "retry_safe", "state_isolated", "stateless" };

const shared_state_removed = std.EnumSet(contract_types.SharedStateProperty).initMany(&.{
    .state_isolated, .pure, .stateless, .read_only, .retry_safe, .deterministic, .idempotent,
});

fn writtenModuleStateProperties() HandlerProperties {
    return .{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = false,
        .has_egress = false,
        .idempotent = false,
        .state_isolated = false,
        .fault_covered = true,
        .injection_safe = true,
    };
}

test "dischargeSpecs names the dependency file and both remedies for a write in an imported file" {
    const allocator = std.testing.allocator;
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [0][]const u8 = .{};
    const provenance = contract_types.PropertyProvenance{
        .state_write = dep_write,
        .state_write_removed = .initMany(&.{.read_only}),
    };

    var diags = try dischargeSpecs(allocator, &declared, writtenModuleStateProperties(), &modules, false, provenance, &.{});
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings(
        "`dep.ts` line 4 writes module state, and a module-state write in any imported file removes `read_only`: remove every write to module state that a ZTS310 row names, or remove `read_only` from the capsule.",
        diags.items[0].suggestion orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("dep.ts", diags.items[0].cause.?.file orelse return error.TestUnexpectedResult);
}

test "dischargeSpecs keeps the entry remedy for a write with no file" {
    const allocator = std.testing.allocator;
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [0][]const u8 = .{};
    const provenance = contract_types.PropertyProvenance{
        .state_write = site_write,
        .state_write_removed = .initMany(&.{.read_only}),
    };

    var diags = try dischargeSpecs(allocator, &declared, writtenModuleStateProperties(), &modules, false, provenance, &.{});
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings(
        "line 4 writes module state: copy the value into a local before the write, or move the state to zttp:cache.",
        diags.items[0].suggestion orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(diags.items[0].cause.?.file == null);
}

test "the default profile names the dependency file for a write in an imported file" {
    const allocator = std.testing.allocator;
    const modules: [0][]const u8 = .{};
    const provenance = contract_types.PropertyProvenance{
        .state_write = dep_write,
        .state_write_removed = shared_state_removed,
    };

    var diags = try dischargeSpecs(allocator, &shared_state_names, writtenModuleStateProperties(), &modules, true, provenance, &.{});
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    const suggestion = diags.items[0].suggestion orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(
        u8,
        suggestion,
        " The write to module state at `dep.ts` line 4 removes deterministic, idempotent, pure, read_only, retry_safe, state_isolated, stateless. To keep them, remove every write to module state that a ZTS310 row names.",
    ));
}

test "the default profile keeps the entry sentence for a write with no file" {
    const allocator = std.testing.allocator;
    const modules: [0][]const u8 = .{};
    const provenance = contract_types.PropertyProvenance{
        .state_write = site_write,
        .state_write_removed = shared_state_removed,
    };

    var diags = try dischargeSpecs(allocator, &shared_state_names, writtenModuleStateProperties(), &modules, true, provenance, &.{});
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    const suggestion = diags.items[0].suggestion orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(
        u8,
        suggestion,
        " The write to module state at line 4 removes deterministic, idempotent, pure, read_only, retry_safe, state_isolated, stateless. To keep them, copy the value into a local before the write, or move the state to zttp:cache.",
    ));
}

test "dischargeCapsule keeps the helper remedy for a cause with no file" {
    const allocator = std.testing.allocator;
    const declared: [1][]const u8 = .{"read_only"};
    const facts = CapsuleFacts{
        .total = true,
        .pure = true,
        .read_only = false,
        .deterministic = true,
        .state_write = site_write,
        .state_write_removed = .initMany(&.{.read_only}),
    };

    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings(
        "line 4 writes module state: copy the value into a local before the write, or move the state to zttp:cache.",
        diags.items[0].suggestion orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(diags.items[0].cause.?.file == null);
}

/// Discharge a contract whose write cause has a file, clone a diagnostic, and
/// free everything. Every allocation sits behind `allocator`.
fn dischargeAndCloneCauseWithFile(allocator: std.mem.Allocator) !void {
    var contract = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);
    contract.owned_state_write_file = try allocator.dupe(u8, "dep.ts");
    contract.property_provenance = .{
        .state_write = .{ .line = 4, .column = 12, .snippet = contract_types.state_write_snippet, .file = contract.owned_state_write_file },
        .state_write_removed = .initMany(&.{.read_only}),
    };
    const declared: [1][]const u8 = .{"read_only"};
    const modules: [0][]const u8 = .{};
    contract.spec_diagnostics = try dischargeSpecs(allocator, &declared, writtenModuleStateProperties(), &modules, false, contract.property_provenance, &.{});

    var copy = try contract.spec_diagnostics.items[0].clone(allocator);
    defer copy.deinit(allocator);
    try std.testing.expectEqualStrings("dep.ts", copy.cause.?.file orelse return error.TestUnexpectedResult);
    // The clone owns its file: it is not the contract's allocation.
    try std.testing.expect(copy.cause.?.file.?.ptr != contract.owned_state_write_file.?.ptr);
}

test "a diagnostic owns the file of its cause across discharge, clone, and free" {
    try dischargeAndCloneCauseWithFile(std.testing.allocator);
}

test "a failed allocation while discharging or cloning a cause with a file leaks nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, dischargeAndCloneCauseWithFile, .{});
}

test "dischargeCapsule owns the file of a cause that has one" {
    const allocator = std.testing.allocator;
    const declared: [1][]const u8 = .{"read_only"};
    const facts = CapsuleFacts{
        .read_only = false,
        .state_write = dep_write,
        .state_write_removed = .initMany(&.{.read_only}),
    };

    var diags = try dischargeCapsule(allocator, &declared, facts);
    defer freeDiags(allocator, &diags);

    try std.testing.expectEqualStrings("dep.ts", diags.items[0].cause.?.file orelse return error.TestUnexpectedResult);
    try std.testing.expect(diags.items[0].cause.?.file.?.ptr != dep_write.file.?.ptr);
}
