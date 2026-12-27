//! CheckResult data type plus its presentation helpers (formatProofCard), the
//! options and observers of a check, and the report of a source that the front
//! end refuses. The orchestrators that produce CheckResult values live in
//! precompile_check_run.zig.

const std = @import("std");
const zts = @import("zts");
const pcc = @import("zttp_proof_checker");
const diagnostic_catalog = zts.DiagnosticCatalog;

const handler_contract = zts.handler_contract;
const HandlerContract = zts.HandlerContract;
const json_diag = @import("json_diagnostics.zig");
const builtin = @import("builtin");
const imports_mod = @import("precompile_imports.zig");
const ImportReader = imports_mod.ImportReader;
const stderr_mod = @import("precompile_stderr.zig");
const debugPrint = stderr_mod.debugPrint;
const printParseErrors = stderr_mod.printParseErrors;

/// The analysis stages `runCheckOnlyFromSourceWithOptions` can run, in pipeline order.
/// A stage is recorded once its work has been performed, including when it
/// then reports errors. A stage the pipeline skips is absent, which is the
/// point: the diagnostic corpus pins this set, so a `good` case cannot pass
/// because a stage never ran (the type checker, for one, runs only when the
/// type environment exists).
pub const Stage = enum {
    strip,
    parse,
    imports,
    boolean,
    types,
    strict,
    verifier,
    flow,
    contract,
    policy,
    paths,
    trace,
    spec,
    canonical,
};

pub const StageSet = std.EnumSet(Stage);

pub const CheckResult = struct {
    /// A stopped analyzer has no verdict. Repair consumers propagate this error.
    analyzer_error: ?anyerror = null,
    /// Which stages ran. Internal record for the corpus gate; never part of
    /// the `--json` output.
    stages_run: StageSet = StageSet.empty,
    line_count: u32 = 0,
    parse_errors: u32 = 0,
    bool_errors: u32 = 0,
    bool_warnings: u32 = 0,
    type_errors: u32 = 0,
    strict_errors: u32 = 0,
    strict_warnings: u32 = 0,
    /// Idiom-channel diagnostics: a better spelling for code that is already
    /// correct. Counted apart from warnings and reported apart from them,
    /// because a warning sets a non-zero exit code and spec 4.2.1 says a
    /// non-idiomatic spelling never fails a build.
    strict_advisories: u32 = 0,
    is_typescript: bool = false,
    /// The file declares a handler. Set right after parsing, so a check that
    /// stops early or skips the contract still reports it. Null when parsing
    /// failed, so nothing is known.
    has_handler: ?bool = null,
    /// Every relative import of the handler was read, type-checked, and followed.
    /// False when a file cannot be read, a helper fails its type check, a chain
    /// is cyclic or deeper than `max_import_depth`, or an import has no
    /// followable target. Stays true when the contract stage never loaded the
    /// imports; read it only for a result that has a contract.
    imports_complete: bool = true,
    verify_ran: bool = false,
    verify_errors: u32 = 0,
    verify_warnings: u32 = 0,
    flow_errors: u32 = 0,
    flow_warnings: u32 = 0,
    /// Constructs the flow interpreter could not follow. Zero over every frozen
    /// corpus case; any other count clears the proven properties.
    flow_unresolved: usize = 0,
    /// Refusals of the module graph of a handler with file imports: a link
    /// failure, an import with no type, an API schema conflict, or a proof fold.
    /// Dependency checker errors count in the field of their stage.
    link_errors: u32 = 0,
    canonical_errors: u32 = 0,
    /// Capability-policy violations (POL0xx). Only ever non-zero when the
    /// caller supplied a policy; a project that declares none cannot fail this.
    policy_errors: u32 = 0,
    exhaustive_returns: bool = false,
    results_safe: bool = false,
    optionals_safe: bool = false,
    /// Set only by the verifier. A file with no handler never runs it.
    state_isolated: bool = false,
    /// Set only when the verifier ran clean.
    no_unreachable: bool = false,
    paths_enumerated: u32 = 0,
    paths_exhaustive: bool = false,
    /// Why coverage is or is not complete. A static string, so nothing owns it.
    paths_coverage_note: []const u8 = "exhaustive",
    max_io_depth: ?u32 = null,
    /// Failable call sites the path walk recorded, and how many of them have a
    /// failure path. Call sites, not paths.
    fault_total: u32 = 0,
    fault_covered: u32 = 0,
    /// Failable calls the walk never recorded on any path. They are in neither
    /// count above, and each one blocks `fault_covered`.
    fault_unseen: u32 = 0,
    properties: ?handler_contract.HandlerProperties = null,
    contract: ?HandlerContract = null,
    /// Structured diagnostics for JSON output mode.
    json_diagnostics: std.ArrayList(json_diag.JsonDiagnostic) = .empty,
    /// Pre-rendered `proofTrace` JSON object: per-property reasoning for the
    /// proof card (how each proof was discharged, or the counterexample that
    /// broke it). Null when no contract was produced. Owned by CheckResult.
    proof_trace_json: ?[]u8 = null,

    pub fn totalErrors(self: *const CheckResult) u32 {
        return self.parse_errors + self.link_errors + self.bool_errors + self.type_errors + self.strict_errors + self.verify_errors + self.flow_errors + self.canonical_errors + self.policy_errors + self.specErrors();
    }

    pub fn totalWarnings(self: *const CheckResult) u32 {
        return self.bool_warnings + self.strict_warnings + self.verify_warnings + self.flow_warnings + self.specWarnings();
    }

    pub fn deinit(self: *CheckResult, allocator: std.mem.Allocator) void {
        if (self.contract) |*c| c.deinit(allocator);
        // Checker diagnostics own a heap copy of their message (duped at
        // capture so it outlives the checker allocator); free those here.
        // Static-string messages keep `message_owned` false and are skipped.
        for (self.json_diagnostics.items) |*d| d.deinit(allocator);
        self.json_diagnostics.deinit(allocator);
        if (self.proof_trace_json) |ptj| allocator.free(ptj);
    }

    /// Error-severity spec diagnostics: handler Spec ZTS500/501/502, helper
    /// capsule ZTS500/502, ZTS606, and the error-level Effects diagnostics
    /// (ZTS503/504/506/607). Warning-level entries are excluded so an
    /// over-declared `Effects<...>` ceiling never fails a build.
    pub fn specErrors(self: *const CheckResult) u32 {
        const contract = if (self.contract) |*c| c else return 0;
        var n: u32 = 0;
        for (contract.spec_diagnostics.items) |d| {
            if (d.kind.severity() == .err) n += 1;
        }
        return n;
    }

    /// Warning-severity spec diagnostics: ZTS505 over-declaration and the
    /// docs-mode ZTS508 missing-capsule prompt.
    fn specWarnings(self: *const CheckResult) u32 {
        const contract = if (self.contract) |*c| c else return 0;
        var n: u32 = 0;
        for (contract.spec_diagnostics.items) |d| {
            if (d.kind.severity() == .warn) n += 1;
        }
        return n;
    }
};

pub fn syncCheckResultProperties(result: *CheckResult) void {
    if (result.contract) |*contract| {
        result.properties = contract.properties;
    } else {
        result.properties = null;
    }
}

pub fn appendSpecDiagnosticsJson(
    allocator: std.mem.Allocator,
    result: *CheckResult,
    handler_path: []const u8,
) void {
    const contract = if (result.contract) |*c| c else return;
    for (contract.spec_diagnostics.items) |diag| {
        const code = diagnostic_catalog.specCode(diag.kind);
        // Single source of truth shared with the human card (formatProofCard):
        // both take the base text from `specDiagnosticMessage`, the failing
        // names from `specDiagnosticSubject`, and the suffix from
        // `spec_suffix_with_cause`/`spec_suffix_plain`. The suffix was the half
        // that drifted - the card spelled its own, without `diag.cause`.
        //
        // Owned rather than static, because naming the spec means building the
        // string. A failed allocation falls back to the base text: a message
        // without the name is what shipped until now, and is better than
        // dropping the diagnostic.
        const owned_message: ?[]u8 = specDiagnosticMessageAlloc(allocator, diag) catch null;
        const message: []const u8 = owned_message orelse specDiagnosticMessage(diag);
        result.json_diagnostics.append(allocator, .{
            .code = code,
            .severity = if (diag.kind.severity() == .warn) "warning" else "error",
            .message = message,
            .message_owned = owned_message != null,
            .file = if (diag.site) |site| (site.file orelse handler_path) else handler_path,
            .line = if (diag.site) |site| site.line else contract.handler.line,
            .column = @intCast(@min(if (diag.site) |site| site.column else contract.handler.column, std.math.maxInt(u16))),
            .suggestion = diag.suggestion,
        }) catch {
            if (owned_message) |owned| allocator.free(owned);
        };
    }
}

/// Opt-in docs mode: ask every exported helper to carry an explicit
/// `Proof<...>` capsule (ZTS508). Off by default and warning-only - it never
/// fails a build. Diagnostics are appended to `result.json_diagnostics`;
/// non-exported helpers are untouched.
///
/// The effects half is gone. It asked for a ceiling on exactly the helpers
/// ZTS610 already refuses - exported, undeclared, nonempty inferred row - once
/// `handler_reachable` came off ZTS610, so it added a warning behind a flag
/// where an unconditional error already stood. The proof half stays because
/// ZTS611 fires only when the handler declares a proof-supported `Proof<T, P>`
/// and this fires whether or not it does.
pub fn appendExportCapsuleDiagnostics(
    allocator: std.mem.Allocator,
    result: *CheckResult,
    handler_path: []const u8,
) void {
    const contract = if (result.contract) |*c| c else return;
    for (contract.function_capsules.items) |cap| {
        if (!cap.exported or cap.declared.items.len > 0) continue;
        var proven_buf: [4][]const u8 = undefined;
        // Same rule: a helper with nothing proved about it has no capsule to
        // write down.
        const repair = computedCapsuleRepair(allocator, "Proof", provenPropertyNames(cap, &proven_buf)) orelse continue;
        result.json_diagnostics.append(allocator, .{
            .code = diagnostic_catalog.specCode(.missing_proof_capsule_export),
            .severity = "warning",
            .message = "exported helper carries no Proof<...> capsule",
            .file = handler_path,
            .line = cap.line,
            .column = 0,
            .suggestion = repair,
            .suggestion_owned = true,
        }) catch allocator.free(repair);
    }
}

/// Build the exact annotation an author should write, from the set the
/// compiler already inferred. D2 5 asks for a repair "computed from the
/// inferred row": `Effects<T, "clock" | "crypto">` tells the author (and the
/// agent) what to type, where a `"..."` placeholder makes them re-derive what
/// the compiler just worked out. Caller owns the result.
fn computedCapsuleRepair(
    allocator: std.mem.Allocator,
    comptime capsule: []const u8,
    names: []const []const u8,
) ?[]u8 {
    if (names.len == 0) return null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    buf.appendSlice(allocator, "annotate the exported helper's return type with `" ++ capsule ++ "<T, ") catch return null;
    for (names, 0..) |name, i| {
        if (i > 0) buf.appendSlice(allocator, " | ") catch return null;
        buf.append(allocator, '"') catch return null;
        buf.appendSlice(allocator, name) catch return null;
        buf.append(allocator, '"') catch return null;
    }
    buf.appendSlice(allocator, ">`.") catch return null;
    return buf.toOwnedSlice(allocator) catch null;
}

/// The capsule properties the compiler proved for a helper, in the order the
/// v1 set declares them.
fn provenPropertyNames(cap: anytype, out: *[4][]const u8) []const []const u8 {
    var n: usize = 0;
    if (cap.proven_total) {
        out[n] = "total";
        n += 1;
    }
    if (cap.proven_pure) {
        out[n] = "pure";
        n += 1;
    }
    if (cap.proven_read_only) {
        out[n] = "read_only";
        n += 1;
    }
    if (cap.proven_deterministic) {
        out[n] = "deterministic";
        n += 1;
    }
    return out[0..n];
}

/// Default canonical profile: public helpers that participate in capability
/// or declared-proof paths carry explicit capsules.
pub fn appendCanonicalPublicHelperDiagnostics(
    allocator: std.mem.Allocator,
    result: *CheckResult,
    handler_path: []const u8,
) void {
    const contract = if (result.contract) |*c| c else return;

    // Spec 5.7 conditions this on export and a nonempty inferred row, and on
    // nothing else. The export is the promise, and who happens to call it today
    // does not change what the module's public surface owes its callers.
    for (contract.function_effect_capsules.items) |cap| {
        if (!cap.exported or cap.declared.items.len > 0 or cap.inferred.items.len == 0) continue;
        const repair = computedCapsuleRepair(allocator, "Effects", cap.inferred.items);
        result.json_diagnostics.append(allocator, .{
            .code = zts.DiagnosticProjection.code(.strict, .canonical_public_helper_effects),
            .severity = "error",
            .message = "public helper reaches capabilities and should declare Effects<...>",
            .file = handler_path,
            .line = cap.line,
            .column = 0,
            .suggestion = repair,
            .suggestion_owned = repair != null,
        }) catch {
            if (repair) |r| allocator.free(r);
        };
        result.canonical_errors += 1;
    }

    // Spec 5.7's other half. An internal ceiling proves nothing the compiler
    // does not already infer, and the handler's budget already bounds every
    // helper it reaches (ZTS607) - so this costs no safety and buys one right
    // answer for where an annotation goes.
    for (contract.function_effect_capsules.items) |cap| {
        if (cap.exported or cap.declared.items.len == 0) continue;
        result.json_diagnostics.append(allocator, .{
            .code = zts.DiagnosticProjection.code(.strict, .canonical_internal_helper_effects),
            .severity = "error",
            .message = "module-internal helper declares an Effects<...> ceiling",
            .file = handler_path,
            .line = cap.line,
            .column = 0,
            .suggestion = "remove the `Effects<...>` ceiling: the compiler infers the row for a module-internal function, and the handler's budget already bounds it. Export the helper if the ceiling is meant to be part of the module's public surface.",
        }) catch {};
        result.canonical_errors += 1;
    }

    if (!declaresProofSupportedSpec(contract.declared_specs.items)) return;
    // Same reading as the effects half above: export is the condition, not
    // reachability from this handler.
    for (contract.function_capsules.items) |cap| {
        if (!cap.exported or cap.declared.items.len > 0) continue;
        var proven_buf: [4][]const u8 = undefined;
        const repair = computedCapsuleRepair(allocator, "Proof", provenPropertyNames(cap, &proven_buf));
        result.json_diagnostics.append(allocator, .{
            .code = zts.DiagnosticProjection.code(.strict, .canonical_public_helper_proof),
            .severity = "error",
            .message = "public helper participates in declared specs and should declare Proof<...>",
            .file = handler_path,
            .line = cap.line,
            .column = 0,
            .suggestion = repair,
            .suggestion_owned = repair != null,
        }) catch {
            if (repair) |r| allocator.free(r);
        };
        result.canonical_errors += 1;
    }
}

fn declaresProofSupportedSpec(specs: []const []const u8) bool {
    for (specs) |name| {
        if (std.mem.eql(u8, name, "total") or
            std.mem.eql(u8, name, "pure") or
            std.mem.eql(u8, name, "read_only") or
            std.mem.eql(u8, name, "deterministic"))
        {
            return true;
        }
    }
    return false;
}

pub fn refreshSpecDiagnostics(allocator: std.mem.Allocator, result: *CheckResult) !void {
    const contract = if (result.contract) |*c| c else return;
    try refreshContractSpecDiagnostics(allocator, contract);
}

/// Discharge the handler specs again against the contract's final properties.
/// `ContractBuilder.build` discharges before the flow pass and the verifier
/// set their properties, so a caller that sets them later calls this last.
///
/// The suggested capsule of an implicit default ZTS500 leaves out the property
/// of each marked ZTS606 row, because a helper with no capsule breaks it and
/// declaring it would give ZTS606.
pub fn refreshContractSpecDiagnostics(allocator: std.mem.Allocator, contract: *HandlerContract) !void {
    // The names borrow from the old rows, which live until the swap below.
    var excluded: std.ArrayList([]const u8) = .empty;
    defer excluded.deinit(allocator);
    for (contract.spec_diagnostics.items) |diag| {
        if (diag.kind == .missing_capsule and diag.implicit_default) try excluded.append(allocator, diag.spec_name);
    }
    // Re-discharge the handler's Proof<T, P> obligations against the freshly
    // classified properties. Capsule diagnostics - those carrying a
    // `function` - come from proof-carrying-function discharge, which this
    // refresh does not re-run; handler-level Effects diagnostics also come
    // from the capability-budget pass. Clone them across so helper
    // ZTS500/ZTS502/ZTS606 and handler ZTS504/ZTS506 entries survive. The
    // clone (rather than a move) keeps `contract.spec_diagnostics` intact
    // until the swap, so an OOM mid-loop leaves both lists individually
    // consistent.
    var refreshed = try zts.spec_discharge.dischargeSpecs(
        allocator,
        contract.declared_specs.items,
        contract.properties,
        contract.modules.items,
        contract.declared_specs_implicit,
        contract.property_provenance,
        excluded.items,
    );
    errdefer {
        for (refreshed.items) |*d| d.deinit(allocator);
        refreshed.deinit(allocator);
    }
    for (contract.spec_diagnostics.items) |*diag| {
        if (preserveDuringSpecRefresh(diag.*)) {
            // The copy has no owner until the list holds it.
            var copy = try diag.clone(allocator);
            refreshed.append(allocator, copy) catch |err| {
                copy.deinit(allocator);
                return err;
            };
        }
    }
    for (contract.spec_diagnostics.items) |*diag| diag.deinit(allocator);
    contract.spec_diagnostics.deinit(allocator);
    contract.spec_diagnostics = refreshed;
}

fn preserveDuringSpecRefresh(diag: zts.SpecDiagnostic) bool {
    if (diag.function != null) return true;
    return switch (diag.kind) {
        .not_discharged,
        .incompatible_with_import,
        .unknown_name,
        => false,
        // exhaustive: every other kind comes from a pass that the refresh does not run, so it is kept.
        else => true,
    };
}

/// The canonical, policy, and spec sections of the card: the diagnostics that
/// `CheckResult.totalErrors` counts and that no stage prints while it runs.
/// `zttp test` and `zttp dev` call this on failure so their counts have lines.
pub fn formatFailureSections(writer: anytype, r: *const CheckResult, filename: []const u8) void {
    if (hasCanonicalDiagnostic(r.json_diagnostics.items)) {
        writer.print("\n  Canonical diagnostics:\n", .{}) catch return;
        for (r.json_diagnostics.items) |d| {
            if (!isCanonicalDiagnostic(d.code)) continue;
            writer.print(
                "    {s} ({s}) {s}:{d}:{d}  {s}\n",
                .{ d.code, d.severity, d.file, d.line, d.column, d.message },
            ) catch return;
            if (d.suggestion) |suggestion| {
                writer.print("      help: {s}\n", .{suggestion}) catch return;
            }
        }
    }

    if (hasPolicyDiagnostic(r.json_diagnostics.items)) {
        writer.print("\n  Capability policy diagnostics:\n", .{}) catch return;
        for (r.json_diagnostics.items) |d| {
            if (!isPolicyDiagnostic(d.code)) continue;
            writer.print(
                "    {s} ({s}) {s}:{d}:{d}  {s}\n",
                .{ d.code, d.severity, d.file, d.line, d.column, d.message },
            ) catch return;
            if (d.suggestion) |suggestion| {
                writer.print("      help: {s}\n", .{suggestion}) catch return;
            }
        }
    }

    // Spec/Effects diagnostics live in contract.spec_diagnostics, not in
    // json_diagnostics, so the human card must render them here or the printed
    // error lines fall short of the footer count (e.g. a Spec-less handler
    // trips ZTS500 in `specErrors()` but otherwise prints nothing).
    if (r.contract) |*contract| {
        if (r.specErrors() > 0) {
            writer.print("\n  Spec diagnostics:\n", .{}) catch return;
            for (contract.spec_diagnostics.items) |d| {
                if (d.kind.severity() != .err) continue;
                const place_file = if (d.site) |site| (site.file orelse filename) else filename;
                const place_line = if (d.site) |site| site.line else contract.handler.line;
                const place_column = if (d.site) |site| site.column else contract.handler.column;
                writer.print(
                    "    {s} (error) {s}:{d}:{d}  {s}",
                    .{ diagnostic_catalog.specCode(d.kind), place_file, place_line, place_column, specDiagnosticMessage(d) },
                ) catch return;
                if (specDiagnosticSubject(d)) |subject| {
                    if (d.cause) |cause| {
                        if (cause.file) |file| {
                            writer.print(
                                spec_suffix_with_file_cause,
                                .{ subject, file, cause.line, cause.column, cause.snippet },
                            ) catch return;
                        } else {
                            writer.print(
                                spec_suffix_with_cause,
                                .{ subject, cause.line, cause.column, cause.snippet },
                            ) catch return;
                        }
                    } else {
                        writer.print(spec_suffix_plain, .{subject}) catch return;
                    }
                }
                writer.print("\n", .{}) catch return;
                if (d.suggestion) |suggestion| {
                    writer.print("      help: {s}\n", .{suggestion}) catch return;
                }
            }
        }
    }
}

/// The driver diagnostics (ZTS000): a file that could not be read, and a
/// `requiredProperties` refusal. The proof card prints them before its stages.
/// The doctor and `zttp test` failure reports print them with the sections.
pub fn formatDriverDiagnostics(writer: anytype, r: *const CheckResult) void {
    for (r.json_diagnostics.items) |d| {
        if (!std.mem.eql(u8, d.code, diagnostic_catalog.driverCode(.compiler_io_failure))) continue;
        writer.print("    {s} ({s}) {s}:{d}:{d}  {s}\n", .{
            d.code, d.severity, d.file, d.line, d.column, d.message,
        }) catch return;
        if (d.suggestion) |suggestion| {
            writer.print("      help: {s}\n", .{suggestion}) catch return;
        }
    }
}

/// Format a structured proof card showing what the compiler proved.
pub fn formatProofCard(writer: anytype, r: *const CheckResult, filename: []const u8) void {
    writer.print("\ncheck: {s}\n\n", .{filename}) catch return;

    formatDriverDiagnostics(writer, r);

    // Parse
    writeDotted(writer, "Parse", 24);
    if (r.parse_errors > 0) {
        writer.print("FAIL ({d} errors)\n", .{r.parse_errors}) catch return;
    } else {
        writer.print("OK ({d} lines)\n", .{r.line_count}) catch return;
    }

    // A parse failure returns before these stages, so their line must not read OK.
    const skipped = "SKIPPED (parse failed)\n";
    const parse_failed = r.parse_errors > 0;

    // Types
    if (r.is_typescript) {
        writeDotted(writer, "Types", 24);
        if (parse_failed) {
            writer.writeAll(skipped) catch return;
        } else if (r.type_errors > 0) {
            writer.print("FAIL ({d} errors)\n", .{r.type_errors}) catch return;
        } else {
            writer.print("OK\n", .{}) catch return;
        }
    }

    // Sound mode
    writeDotted(writer, "Sound mode", 24);
    if (parse_failed) {
        writer.writeAll(skipped) catch return;
    } else if (r.bool_errors > 0) {
        writer.print("FAIL ({d} errors)\n", .{r.bool_errors}) catch return;
    } else {
        writer.print("OK\n", .{}) catch return;
    }

    // Strict profile
    writeDotted(writer, "Strict ZigTS", 24);
    if (parse_failed) {
        writer.writeAll(skipped) catch return;
    } else if (r.strict_errors > 0) {
        writer.print("FAIL ({d} errors)\n", .{r.strict_errors}) catch return;
    } else {
        writer.print("OK\n", .{}) catch return;
    }

    // The module graph of a handler with file imports. A single-module check
    // never refuses here, so its card has no such line.
    if (r.link_errors > 0) {
        writeDotted(writer, "Module graph", 24);
        writer.print("FAIL ({d} errors)\n", .{r.link_errors}) catch return;
    }

    // Verification
    if (r.verify_ran) {
        writer.print("\n  Verification:\n", .{}) catch return;
        writeProven(writer, "exhaustive_returns", r.verify_errors == 0 and r.exhaustive_returns);
        writeProven(writer, "results_safe", r.results_safe);
        writeProven(writer, "optionals_safe", r.optionals_safe);
        writeProven(writer, "state_isolated", r.state_isolated);
        writeProven(writer, "no_unreachable", r.no_unreachable);
    }

    // Properties
    if (r.properties) |props| {
        writer.print("\n  Properties:\n", .{}) catch return;
        writeProven(writer, "retry_safe", props.retry_safe);
        writeProven(writer, "idempotent", props.idempotent);
        writeProven(writer, "injection_safe", props.injection_safe);
        writeProven(writer, "deterministic", props.deterministic);
        writeProven(writer, "read_only", props.read_only);
        writeProven(writer, "cost_bounded", props.cost_bounded);
        writeProven(writer, "fault_covered", props.fault_covered);
        // Opt-in: a handler that is public by design does not fail it.
        if (props.authenticated) writeProven(writer, "authenticated", true);

        writer.print("\n  Security:\n", .{}) catch return;
        writeProven(writer, "no_secret_leakage", props.no_secret_leakage);
        writeProven(writer, "no_credential_leak", props.no_credential_leakage);
        writeProven(writer, "input_validated", props.input_validated);
    }

    // Summary stats
    writer.print("\n", .{}) catch return;
    if (r.fault_total > 0 or r.fault_unseen > 0) {
        writer.print("  Fault coverage: {d}/{d} failable call sites covered", .{ r.fault_covered, r.fault_total }) catch return;
        if (r.fault_unseen > 0) {
            writer.print(", {d} not on any path", .{r.fault_unseen}) catch return;
        }
        writer.print("\n", .{}) catch return;
    }
    if (r.paths_enumerated > 0) {
        // The note names the actual cause. A single bool made every cause read
        // as whichever one this line happened to name, which was "limit
        // reached" for a handler nowhere near the limit.
        writer.print("  Execution paths: {d} ({s})\n", .{ r.paths_enumerated, r.paths_coverage_note }) catch return;
    }
    if (r.max_io_depth) |depth| {
        writer.print("  Max I/O depth: {d}\n", .{depth}) catch return;
    }
    writeCostBound(writer, r);
    writeDeployVerdict(writer, r);

    formatFailureSections(writer, r, filename);

    if (r.strict_advisories > 0) {
        writer.print(
            "\n  {d} errors, {d} warnings, {d} advisories\n",
            .{ r.totalErrors(), r.totalWarnings(), r.strict_advisories },
        ) catch return;
    } else {
        writer.print("\n  {d} errors, {d} warnings\n", .{ r.totalErrors(), r.totalWarnings() }) catch return;
    }
}

/// The spec names a diagnostic is about, when it has any to report.
///
/// `SpecDiagnostic` carries `spec_name`. A message that discards it tells a
/// handler declaring twelve properties that one of them was not discharged and
/// never which. The name is free; it is already computed.
///
/// Null for the implicit-default cases, which have no declared name, and for the
/// `Effects<...>` kinds, whose `spec_name` is the literal "Effects" rather than
/// anything a reader could act on. A marked `.missing_capsule` row is the one
/// exception: its `spec_name` is the single property that the helper breaks, so
/// the row keeps its subject.
fn specDiagnosticSubject(diag: zts.SpecDiagnostic) ?[]const u8 {
    if (diag.implicit_default and diag.kind != .missing_capsule) return null;
    if (diag.spec_name.len == 0) return null;
    return switch (diag.kind) {
        .not_discharged,
        .incompatible_with_import,
        .unknown_name,
        .missing_capsule,
        => diag.spec_name,
        // exhaustive: the other kinds are about a row or a budget, not one spec, so their message takes no spec suffix.
        else => null,
    };
}

/// `specDiagnosticMessage` with the failing spec names appended. Caller owns
/// the result. Used where a message is stored rather than printed.
/// The suffix both surfaces append to a spec diagnostic: which spec failed and,
/// when the classifier recorded one, the site that demoted it.
///
/// One pair of format strings rather than two copies. The card kept only the
/// first half while `--json` printed both, so `zttp check` named the spec and
/// left out the line number - the half that turns one property into one edit.
const spec_suffix_with_cause = " (failing spec: {s}; demoted at line {d}:{d} by `{s}`)";
/// The same suffix for a cause in a file other than the file of the
/// diagnostic's site. The file takes the place of the word "line".
const spec_suffix_with_file_cause = " (failing spec: {s}; demoted at {s}:{d}:{d} by `{s}`)";
const spec_suffix_plain = " (failing spec: {s})";

fn specDiagnosticMessageAlloc(
    allocator: std.mem.Allocator,
    diag: zts.SpecDiagnostic,
) ![]u8 {
    const base = specDiagnosticMessage(diag);
    const subject = specDiagnosticSubject(diag) orelse return allocator.dupe(u8, base);
    if (diag.cause) |cause| {
        if (cause.file) |file| {
            return allocator.print("{s}" ++ spec_suffix_with_file_cause, .{ base, subject, file, cause.line, cause.column, cause.snippet });
        }
        return allocator.print("{s}" ++ spec_suffix_with_cause, .{ base, subject, cause.line, cause.column, cause.snippet });
    }
    return allocator.print("{s}" ++ spec_suffix_plain, .{ base, subject });
}

/// Human-readable message for a spec/Effects diagnostic, mirroring the JSON
/// text in `appendSpecDiagnosticsJson` so the card and `--json` agree.
fn specDiagnosticMessage(diag: zts.SpecDiagnostic) []const u8 {
    if (diag.implicit_default) {
        switch (diag.kind) {
            .not_discharged => return "handler returns no Proof<T, P> capsule; the default proof profile demands a property this handler does not hold",
            .incompatible_with_import => return "handler returns no Proof<T, P> capsule; the default profile's read_only conflicts with a stateful module import",
            .missing_capsule => return "helper breaks a property of the default proof profile and carries no Proof<...> capsule",
            // exhaustive: the other kinds have one text, which the switch below returns.
            else => {},
        }
    }
    return switch (diag.kind) {
        .not_discharged => if (diag.function != null) "helper's declared Proof capsule does not hold" else "declared Proof capsule was not discharged by handler proof",
        .incompatible_with_import => "declared Proof capsule is incompatible with imported module",
        .unknown_name => "declared Proof capsule name is not recognized",
        .missing_capsule => "helper breaks a handler-demanded property and carries no Proof<...> capsule",
        .effect_undeclared => "function reaches a capability outside its declared Effects<...> ceiling",
        .effect_unknown_capability => "Effects<...> names an unknown capability",
        .effect_over_declared => "declared capability is never reached by the function",
        .budget_exceeded => "handler reaches a capability outside its declared Effects<...> budget",
        .helper_budget_exceeded => "helper reaches a capability outside the handler's Effects<...> budget",
        .missing_proof_capsule_export => "exported helper carries no Proof<...> capsule",
        .effect_ceiling_not_literal => "Effects<...> names its capabilities with something other than a closed union of string literals, so no ceiling was read",
        .effect_row_lower_bound => "function calls through a value the compiler cannot resolve, so its effect row is a lower bound and cannot discharge a ceiling",
        .schema_not_compilable => "a validation call names a schema zttp:validate cannot compile, so it fails on every input",
    };
}

fn isCanonicalDiagnostic(code: []const u8) bool {
    return zts.PolicyCatalog.isCanonicalProfileCode(code);
}

fn hasCanonicalDiagnostic(diagnostics: []const json_diag.JsonDiagnostic) bool {
    for (diagnostics) |d| {
        if (isCanonicalDiagnostic(d.code)) return true;
    }
    return false;
}

fn isPolicyDiagnostic(code: []const u8) bool {
    const rule = zts.PolicyCatalog.findByCode(code) orelse return false;
    return rule.category == .policy;
}

fn hasPolicyDiagnostic(diagnostics: []const json_diag.JsonDiagnostic) bool {
    for (diagnostics) |d| {
        if (isPolicyDiagnostic(d.code)) return true;
    }
    return false;
}

const dots = &@as([32:0]u8, @splat('.'));

fn writeDotted(writer: anytype, label: []const u8, width: usize) void {
    writer.print("  {s} ", .{label}) catch return;
    const pad = @min(width -| (label.len + 1), dots.len);
    writer.writeAll(dots[0..pad]) catch return;
    writer.writeAll(" ") catch return;
}

fn writeProven(writer: anytype, label: []const u8, proven: bool) void {
    writer.print("    {s} ", .{label}) catch return;
    const pad = @min(20 -| label.len, dots.len);
    writer.writeAll(dots[0..pad]) catch return;
    writer.writeAll(if (proven) " PROVEN\n" else " ---\n") catch return;
}

/// The `Deploy` line: each property that production acceptance requires and that this handler
/// does not hold, with the cause when the contract has one. No line when nothing is refused. A
/// check with errors has no line, because it already refuses the handler.
fn writeDeployVerdict(writer: anytype, r: *const CheckResult) void {
    if (r.totalErrors() > 0) return;
    const properties = r.properties orelse return;
    const contract = if (r.contract) |*c| c else return;
    var refused = false;
    inline for (pcc.policy.production.required) |requirement| {
        const held = switch (requirement.property) {
            .response_total => r.exhaustive_returns,
            .results_checked => r.results_safe,
            .no_secret_leakage => properties.no_secret_leakage,
            // exhaustive: a requirement with no arm does not compile, so the card cannot omit it.
            else => @compileError("the check card must learn the production requirement " ++ @tagName(requirement.property)),
        };
        if (!held) {
            if (refused) {
                writer.writeAll("; ") catch return;
            } else {
                writeDotted(writer, "Deploy", 24);
                writer.writeAll("REFUSED (") catch return;
                refused = true;
            }
            const name = @tagName(requirement.property);
            writer.writeAll(name) catch return;
            if (contract.property_provenance.causeFor(name)) |cause| {
                if (cause.file) |file| {
                    writer.print(": {s}:{d}, {s}", .{ file, cause.line, cause.snippet }) catch return;
                } else {
                    writer.print(": line {d}, {s}", .{ cause.line, cause.snippet }) catch return;
                }
            }
        }
    }
    if (refused) writer.writeAll(")\n") catch return;
}

fn writeCostBound(writer: anytype, r: *const CheckResult) void {
    const contract = if (r.contract) |*c| c else return;
    const envelope = contract.cost_envelope orelse return;
    switch (envelope.total) {
        .constant => {},
        .linear => |linear| {
            writer.print(
                "  Cost bound: {d}+{d}*|source| (line {d})\n",
                .{ linear.base, linear.coefficient, linear.source.line },
            ) catch return;
        },
        .unbounded => |source| {
            writer.print(
                "  Cost bound: unbounded (line {d}) - see cost_bounded\n",
                .{source.line},
            ) catch return;
        },
    }
}

test "a spec diagnostic names the spec it is about" {
    // A handler declaring twelve properties, told that one of them was not
    // discharged, must also be told which.
    const allocator = std.testing.allocator;

    const named = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "fault_covered",
    });
    defer allocator.free(named);
    try std.testing.expectEqualStrings(
        "declared Proof capsule was not discharged by handler proof (failing spec: fault_covered)",
        named,
    );

    // A comma-joined name set is what the builder produces when several
    // properties fail at once, and it has to read as a list rather than as one
    // odd identifier.
    const several = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "fault_covered, cost_bounded",
    });
    defer allocator.free(several);
    try std.testing.expectEqualStrings(
        "declared Proof capsule was not discharged by handler proof " ++
            "(failing spec: fault_covered, cost_bounded)",
        several,
    );

    // No capsule was authored, so there is no declared name to report and the
    // message must not invent one.
    const implicit = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "fault_covered",
        .implicit_default = true,
    });
    defer allocator.free(implicit);
    try std.testing.expectEqualStrings(
        "handler returns no Proof<T, P> capsule; the default proof profile " ++
            "demands a property this handler does not hold",
        implicit,
    );

    // The classifier's demotion site, when it recorded one. Naming the spec
    // narrows twelve candidates to one; naming the line makes it one edit.
    const with_cause = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "deterministic",
        .cause = .{ .line = 2, .column = 34, .snippet = "Date.now()" },
    });
    defer allocator.free(with_cause);
    try std.testing.expectEqualStrings(
        "declared Proof capsule was not discharged by handler proof " ++
            "(failing spec: deterministic; demoted at line 2:34 by `Date.now()`)",
        with_cause,
    );

    // An Effects diagnostic carries the literal "Effects" as its spec_name,
    // which names nothing a reader could act on.
    try std.testing.expect(specDiagnosticSubject(.{
        .kind = .effect_undeclared,
        .spec_name = "Effects",
    }) == null);
}

test "a spec diagnostic names the file of a cause in an imported file" {
    const allocator = std.testing.allocator;

    const in_dependency = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "read_only",
        .cause = .{ .line = 4, .column = 12, .snippet = zts.handler_contract.state_write_snippet, .file = "dep.ts" },
    });
    defer allocator.free(in_dependency);
    try std.testing.expectEqualStrings(
        "declared Proof capsule was not discharged by handler proof " ++
            "(failing spec: read_only; demoted at dep.ts:4:12 by `a write to module state`)",
        in_dependency,
    );
}

test "a spec diagnostic with a cause and a site file keeps the line-only suffix" {
    // A helper capsule row sits in its own file, `b.ts`, and its cause names no
    // file: the file of the site is the file of the line.
    const allocator = std.testing.allocator;

    const in_site_file = try specDiagnosticMessageAlloc(allocator, .{
        .kind = .not_discharged,
        .spec_name = "pure",
        .cause = .{ .line = 4, .column = 9, .snippet = zts.handler_contract.state_write_snippet },
        .function = "bump",
        .site = .{ .file = "b.ts", .line = 3, .column = 17 },
    });
    defer allocator.free(in_site_file);
    try std.testing.expectEqualStrings(
        "helper's declared Proof capsule does not hold " ++
            "(failing spec: pure; demoted at line 4:9 by `a write to module state`)",
        in_site_file,
    );
}

/// What a check hands an observer once the verifier and flow passes have run.
/// Everything is borrowed and lives only during the callback: copy what you keep.
pub const CheckedView = struct {
    ir_view: zts.IrView,
    atoms: *zts.AtomTable,
    handler_fn: zts.parser.NodeIndex,
    verifier_diagnostics: []const zts.VerifierDiagnostic,
    flow_diagnostics: []const zts.FlowDiagnostic,
};

/// Callback run once per check that reaches the verifier and flow passes.
/// It may fail only with `OutOfMemory`; keep any other failure in `context`.
pub const CheckedObserver = struct {
    context: *anyopaque,
    on_checked: *const fn (context: *anyopaque, checked: CheckedView) error{OutOfMemory}!void,
};

/// Borrowed authority from the production analysis session. The callback runs
/// while the parser, resolved imports, lowered IR, and type checker are live.
pub const AnalysisView = struct {
    module_path: []const u8,
    source: []const u8,
    ir_view: zts.IrView,
    atoms: *zts.AtomTable,
    scopes: *const zts.parser.ScopeAnalyzer,
    type_store: *const zts.parser.type_syntax.Store,
    module_facts: *const zts.pipeline.ModuleFacts,
    type_env: *const zts.TypeEnv,
    type_diagnostics: []const zts.TypeDiagnostic,
};

pub const AnalysisObserver = struct {
    context: *anyopaque,
    on_analysis: *const fn (context: *anyopaque, analysis: AnalysisView) error{OutOfMemory}!void,
};

pub const CheckOptions = struct {
    sql_schema_path: ?[]const u8 = null,
    json_mode: bool = false,
    skip_contract: bool = false,
    /// Use the prepared evaluation graph for a virtual entry from `serve -e`.
    prepared_eval: bool = false,
    /// Include detail rows in the proof card for strict advisories printed in text mode.
    repeat_strict_advisories_in_card: bool = true,
    /// Capability policy JSON source. When present, the contract is validated
    /// against it and each violation becomes a coded POL diagnostic rather than
    /// the `error.PolicyViolation` the build path raises: a check reports, it
    /// does not abort. Null means no policy, which is what a project that
    /// declares none has, and the POL rules stay silent.
    policy_source: ?[]const u8 = null,
    /// Project-pinned proof properties from `zttp.json` (`requiredProperties`).
    /// Empty means no project-level property pin is enforced.
    required_properties: []const []const u8 = &.{},
    /// Where the files the handler imports are read from. Null reads the
    /// working tree. A caller that checks a revision other than the working
    /// tree (the PR gate, for the base side) passes a reader for that
    /// revision, so a helper is analyzed at the revision of the handler that
    /// imports it. Borrowed for the call.
    import_reader: ?ImportReader = null,
    /// Called once after the verifier and flow passes, when the file has a
    /// handler and the earlier stages passed. Observes only: the check's
    /// output does not change.
    observer: ?CheckedObserver = null,
    /// Observe resolved imports, completed intrinsic lowering, and typing.
    /// All pointers are callback-local.
    analysis_observer: ?AnalysisObserver = null,
};

/// Apply source-view coordinates after the recorded diagnostic boundary.
pub fn remapDiagnosticsToSource(
    result: *CheckResult,
    source_view: zts.SourceView,
    already_mapped: usize,
) void {
    const items = result.json_diagnostics.items;
    for (items[@min(already_mapped, items.len)..]) |*diagnostic| {
        const mapped = source_view.position(diagnostic.line, diagnostic.column);
        diagnostic.line = mapped.line;
        diagnostic.column = mapped.column;
    }
}

fn appendCheckAdmissionDiagnostic(
    allocator: std.mem.Allocator,
    result: *CheckResult,
    source: []const u8,
    diagnostic: zts.parser.type_syntax.AdmissionDiagnostic,
    handler_path: []const u8,
) void {
    const projected = json_diag.fromAdmissionError(source, diagnostic, handler_path);
    result.json_diagnostics.append(allocator, projected) catch {};
    if (!builtin.is_test) {
        debugPrint("{s}:{d}:{d}: error[{s}]: {s}{s}{s}\n", .{
            handler_path,
            projected.line,
            projected.column,
            projected.code,
            projected.message,
            if (projected.suggestion != null) "; " else "",
            projected.suggestion orelse "",
        });
    }
}

/// Report why the front end refused a source, under `path`, and say whether it
/// did. An accepted source leaves the result unchanged except for the parse
/// stage. The entry and each dependency of a graph go through here.
pub fn appendSourceRefusals(
    allocator: std.mem.Allocator,
    result: *CheckResult,
    source_owner: *zts.DirectCheckSource,
    source: []const u8,
    path: []const u8,
    json_mode: bool,
) !bool {
    switch (source_owner.outcome().*) {
        .recovered_admission_refused => {
            const start = result.json_diagnostics.items.len;
            const diagnostics = source_owner.selectedAdmissionDiagnostics();
            for (diagnostics) |diagnostic| {
                appendCheckAdmissionDiagnostic(allocator, result, source, diagnostic, path);
            }
            remapDiagnosticsToSource(result, .{ .text = source, .normalize_positions = true }, start);
            result.parse_errors += @intCast(diagnostics.len);
            return true;
        },
        .terminal_admission_refused => |failure| {
            if (source_owner.terminalAdmissionDiagnostic()) |diagnostic| {
                appendCheckAdmissionDiagnostic(allocator, result, source, diagnostic, path);
            }
            if (!builtin.is_test) debugPrint("TypeScript strip error: {}\n", .{zts.prepareErrorForAdmissionFailure(failure)});
            result.parse_errors += 1;
            return true;
        },
        .parser_refused => {
            result.stages_run.insert(.parse);
            const errors = source_owner.parserErrors();
            if (json_mode) {
                for (errors) |parse_error| {
                    var diagnostic = try json_diag.fromParseErrorOwned(allocator, parse_error, path);
                    errdefer diagnostic.deinit(allocator);
                    try result.json_diagnostics.append(allocator, diagnostic);
                }
            } else if (!builtin.is_test) {
                printParseErrors(allocator, source_owner.sourceView(), errors);
            }
            result.parse_errors += @intCast(errors.len);
            return true;
        },
        .accepted => {
            result.stages_run.insert(.parse);
            return false;
        },
    }
}
