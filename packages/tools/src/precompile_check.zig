//! CheckResult data type plus presentation/codegen helpers
//! (formatProofCard, generateTypeDefs). The orchestrators that produce
//! CheckResult values live in precompile.zig.

const std = @import("std");
const builtin = @import("builtin");
const zts = @import("zts");
const diagnostic_catalog = zts.DiagnosticCatalog;

const handler_contract = zts.handler_contract;
const HandlerContract = zts.HandlerContract;
const SpecDiagnostic = zts.SpecDiagnostic;
const json_diag = @import("json_diagnostics.zig");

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

/// Generate TypeScript type definitions for all virtual modules.
pub fn generateTypeDefs(writer: anytype) void {
    writer.print("// Generated by: zts check --types\n// Do not edit manually.\n\n", .{}) catch return;

    // The ABI types the signatures below name. Every one of them is emitted
    // by `returnKindToTs` or by a declared signature, and none was declared
    // here - so a `zttp.d.ts` fed to `tsc` reported "Cannot find name 'Dict'"
    // for a file the zts checker accepts. The declarations are opaque on
    // purpose: this file describes the surface to an external tool, and the
    // zts checker has its own definitions. Its proof and effect capsules
    // project to their value type for external TypeScript tools.
    writer.writeAll(
        \\type Dict<K, V> = { readonly __dict: unique symbol };
        \\type Bytes = { readonly __bytes: unique symbol };
        \\type MessageId = string & { readonly __messageId: unique symbol };
        \\type Proof<Value, Properties> = Value;
        \\type Effects<Value, Ceiling> = Value;
        \\
        \\interface FetchOptions {
        \\  method?: "GET" | "POST" | "PUT" | "PATCH" | "DELETE" | "HEAD" | "OPTIONS";
        \\  headers?: Record<string, string>;
        \\  body?: string | Bytes;
        \\  query?: Record<string, string>;
        \\  maxResponseBytes?: number;
        \\  credential?: string;
        \\}
        \\
        \\
    ) catch return;

    // Request and Response globals
    writer.print(
        \\interface RequestInit {{
        \\  method?: string;
        \\  headers?: Record<string, string>;
        \\  body?: string;
        \\}}
        \\
        \\interface ResponseInit {{
        \\  status?: number;
        \\  headers?: Record<string, string>;
        \\}}
        \\
        \\declare class Request {{
        \\  readonly method: string;
        \\  readonly url: string;
        \\  readonly path: string;
        \\  readonly query: string;
        \\  readonly body: string | undefined;
        \\  readonly headers: Record<string, string>;
        \\}}
        \\
        \\declare class Response {{
        \\  readonly body: string;
        \\  readonly status: number;
        \\  readonly statusText: string;
        \\  readonly ok: boolean;
        \\  readonly headers: Record<string, string>;
        \\  static json(data: unknown, init?: ResponseInit): Response;
        \\  static text(text: string, init?: ResponseInit): Response;
        \\  static html(html: string, init?: ResponseInit): Response;
        \\  static rawJson(json: string, init?: ResponseInit): Response;
        \\  static redirect(url: string, status?: number): Response;
        \\}}
        \\
        \\
    , .{}) catch return;

    const modules = @import("zts").builtin_modules;
    for (modules.all) |binding| {
        writer.print("declare module \"{s}\" {{\n", .{binding.specifier}) catch return;
        for (binding.type_declarations) |type_decl| writer.writeAll(type_decl.typescript) catch return;
        writer.writeAll(binding.typescript_helpers) catch return;
        for (binding.intrinsic_exports) |intrinsic| writer.writeAll(intrinsic.typescript) catch return;
        for (binding.exports) |func| {
            writer.print("  export function {s}(", .{func.name}) catch return;
            const required_arg_count = func.required_arg_count orelse @as(u8, @intCast(@min(func.param_types.len, 255)));
            for (func.param_types, 0..) |pt, i| {
                if (i > 0) writer.print(", ", .{}) catch return;
                const optional_marker: []const u8 = if (i >= required_arg_count) "?" else "";
                writer.print("arg{d}{s}: {s}", .{ i, optional_marker, paramTypeText(func, i, pt) }) catch return;
            }
            writer.print("): {s};\n", .{returnTypeText(binding.specifier, func)}) catch return;
        }
        if (binding.intrinsic_exports.len != 0) {
            writer.writeAll("  export { ") catch return;
            var separator = false;
            for (binding.type_exports) |name| {
                if (separator) writer.writeAll(", ") catch return;
                writer.writeAll(name) catch return;
                separator = true;
            }
            for (binding.intrinsic_exports) |intrinsic| {
                if (separator) writer.writeAll(", ") catch return;
                writer.writeAll(intrinsic.name) catch return;
                separator = true;
            }
            writer.writeAll(" };\n") catch return;
        }
        writer.print("}}\n\n", .{}) catch return;
    }
}

/// The text for parameter `index`: the binding's declared signature when it
/// has one, and the coarse kind otherwise. Every consumer that turns a
/// signature into text goes through this pair, so a declared signature cannot
/// reach one surface and miss another.
fn paramTypeText(
    func: @import("zts").module_binding.FunctionBinding,
    index: usize,
    kind: @import("zts").module_binding.ReturnKind,
) []const u8 {
    if (func.signature) |sig| {
        if (index < sig.params.len) return sig.params[index];
    }
    return returnKindToTs(kind);
}

/// A Result return names the `error` type that the runtime stores for this
/// export, as the checker does. A Result parameter accepts any error.
fn returnTypeText(module: []const u8, func: @import("zts").module_binding.FunctionBinding) []const u8 {
    if (func.signature) |sig| return sig.returns;
    if (func.returns == .result and std.mem.eql(u8, zts.moduleResultErrorText(module, func.name), "string")) {
        return "{ ok: boolean; value?: unknown; error?: string; errors?: unknown }";
    }
    return returnKindToTs(func.returns);
}

fn returnKindToTs(kind: @import("zts").module_binding.ReturnKind) []const u8 {
    return switch (kind) {
        .boolean => "boolean",
        .number => "number",
        .string => "string",
        .object, .result_list, .result_fn => "Record<string, unknown>",
        .undefined => "undefined",
        .unknown => "unknown",
        .optional_string => "string | undefined",
        .optional_object => "Record<string, unknown> | undefined",
        .optional_number => "number | undefined",
        .result => "{ ok: boolean; value?: unknown; error?: unknown; errors?: unknown }",
        .dict => "Dict<unknown, unknown>",
        .bytes => "Bytes",
    };
}

// ---------------------------------------------------------------------------
// Frozen signature corpus (phase 2 exit gate)
//
// The corpus is the `.d.ts` surface `generateTypeDefs` writes from
// `builtin_modules.all`, so it covers every virtual-module export by
// construction and cannot drift from the bindings: adding an export adds a row
// here in the same commit that adds the binding.
// ---------------------------------------------------------------------------

/// Every signature member of every export, as the emitter spells it.
fn forEachSignatureType(
    comptime Ctx: type,
    ctx: *Ctx,
    visit: fn (*Ctx, module: []const u8, export_name: []const u8, position: usize, text: []const u8) anyerror!void,
) !usize {
    var count: usize = 0;
    for (zts.builtinModules) |binding| {
        for (binding.exports) |func| {
            for (func.param_types, 0..) |pt, i| {
                try visit(ctx, binding.specifier, func.name, i, paramTypeText(func, i, pt));
                count += 1;
            }
            try visit(ctx, binding.specifier, func.name, func.param_types.len, returnTypeText(binding.specifier, func));
            count += 1;
        }
    }
    return count;
}

/// Digest every signature member into one rolling hash. Two runs of this over
/// an unchanged binding set must agree, and any signature change moves it - so
/// the pin below is what makes such a change visible in the diff rather than
/// silent.
fn signatureCorpusDigest(allocator: std.mem.Allocator, out_members: *usize) ![32]u8 {
    var pool = zts.TypePool.init(allocator);
    defer pool.deinit(allocator);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const Ctx = struct {
        pool: *zts.TypePool,
        allocator: std.mem.Allocator,
        hasher: *std.crypto.hash.sha2.Sha256,
        /// Duped: `firstUnresolvedName` points into the pool's name storage,
        /// which the next `parseTypeText` may reallocate, so keeping the slice
        /// as a hash key crashes on the next compare.
        unresolved: std.ArrayListUnmanaged([]u8) = .empty,
        fallback_unknown: usize = 0,
        unparsed: usize = 0,
    };
    var ctx: Ctx = .{ .pool = &pool, .allocator = allocator, .hasher = &hasher };
    defer {
        for (ctx.unresolved.items) |name| allocator.free(name);
        ctx.unresolved.deinit(allocator);
    }

    const visit = struct {
        fn f(c: *Ctx, module: []const u8, export_name: []const u8, position: usize, text: []const u8) anyerror!void {
            const idx = zts.parseTypeText(c.pool, c.allocator, text);
            if (idx == zts.null_type_idx) {
                c.unparsed += 1;
                return;
            }
            // `unknown` is a type a binding may declare. `unknown` arrived at
            // any other way is the parser giving up, and a signature that gives
            // up is the fallback this gate exists to refuse.
            if (c.pool.getTag(idx) == .t_unknown_type and !std.mem.eql(u8, text, "unknown")) {
                c.fallback_unknown += 1;
            }
            if (c.pool.firstUnresolvedName(idx)) |name| {
                var known = false;
                for (c.unresolved.items) |seen| {
                    if (std.mem.eql(u8, seen, name)) {
                        known = true;
                        break;
                    }
                }
                if (!known) try c.unresolved.append(c.allocator, try c.allocator.dupe(u8, name));
            }
            const digest = try zts.typeDigest(c.pool, c.allocator, idx);
            c.hasher.update(module);
            c.hasher.update(export_name);
            c.hasher.update(std.mem.asBytes(&position));
            c.hasher.update(&digest);
        }
    }.f;

    out_members.* = try forEachSignatureType(Ctx, &ctx, visit);
    try std.testing.expectEqual(@as(usize, 0), ctx.unparsed);
    try std.testing.expectEqual(@as(usize, 0), ctx.fallback_unknown);

    // Three names in the corpus do not resolve *in this pool*, pinned by
    // exact set rather than tolerated: a fourth appearing in the surface
    // fails here.
    //
    // `Record`, which `.object` and `.optional_object` emit as
    // `Record<string, unknown>`. The pool has no index-signature type, so the
    // application stays over an unresolved base.
    //
    // `object`, from a declared signature that spells the coarse object type
    // by its own name. It is unresolved only here: this gate parses each text
    // in a fresh pool with no environment, and `TypePool.assignableStep` gives
    // `object` a rule of its own, so the checker resolves it where it matters.
    //
    // `FetchOptions`, for the same reason and one step
    // further: each is a real registered alias that
    // `module_types.populateModuleTypes` builds before the export loop, so
    // it resolves everywhere the checker runs and nowhere in this
    // environment-free pool. The gap between the two pipelines is why this set
    // is asserted exactly rather than counted.
    const expected_unresolved = [_][]const u8{ "Record", "object", "FetchOptions" };
    try std.testing.expectEqual(expected_unresolved.len, ctx.unresolved.items.len);
    for (expected_unresolved) |want| {
        var seen = false;
        for (ctx.unresolved.items) |name| {
            if (std.mem.eql(u8, name, want)) seen = true;
        }
        try std.testing.expect(seen);
    }

    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// The committed digest of the whole signature surface. Regenerate deliberately:
/// a diff here is a change to what every handler sees from `zttp:*`.
///
/// Moved by `zttp:sql`'s `sqlMany` and `sqlExec`, which declared `.object` for
/// an array of rows and for `{ rowsAffected, lastInsertRowId? }`.
/// Parameter names are not part of this digest, which covers arity and types.
// Moved 2026-09-28 when A4 changed the fetch return signatures and A3 added sseEvents.
// Measured twice from the retained Phase 3 signature surface.
// Moved 2026-11-02 when a Result return took its error type from
// `module_result_errors.zig` and a Result parameter took `error?: unknown`.
// Moved 2026-12-25 when `ok` and `status` of a `fetch` response became `readonly`.
const frozen_signature_digest = "aecc82bbb86a3f6cd1b65a658926d044577dd8444c8593c5643cee1cf226193e";

test "frozen signature corpus: the gate has an input before it has a verdict" {
    // The floor. A corpus that is empty, or an emitter that writes nothing,
    // satisfies every assertion below over nothing at all - and then gets cited
    // as evidence that every export types.
    try std.testing.expect(zts.builtinModules.len > 0);

    var exports: usize = 0;
    for (zts.builtinModules) |binding| exports += binding.exports.len;
    try std.testing.expect(exports > 0);

    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    generateTypeDefs(&aw.writer);
    const emitted = aw.written();
    try std.testing.expect(emitted.len > 0);

    // Every type name the signatures use is declared in the same file. The
    // emitted surface named `Dict`, `Bytes`, `FetchOptions`, and `MessageId`
    // while the preamble declared none of them, so a `zttp.d.ts` handed to
    // `tsc` reported "Cannot find name 'Dict'" for a handler the zts checker
    // accepts. Asserted by construction rather than by a fixed list: a name
    // that reaches a signature and not the preamble fails here.
    {
        const names = [_][]const u8{ "Dict", "Bytes", "FetchOptions", "MessageId" };
        for (names) |name| {
            if (std.mem.find(u8, emitted, name) == null) continue;
            const declared_type = try allocator.print("type {s}", .{name});
            defer allocator.free(declared_type);
            const declared_iface = try allocator.print("interface {s}", .{name});
            defer allocator.free(declared_iface);
            try std.testing.expect(std.mem.find(u8, emitted, declared_type) != null or
                std.mem.find(u8, emitted, declared_iface) != null);
        }
    }

    // Coverage, not mere presence: one `declare module` per module and one
    // `export function` per export, so an emitter that silently dropped a
    // module fails here rather than shrinking the corpus in silence.
    try std.testing.expectEqual(zts.builtinModules.len, std.mem.count(u8, emitted, "declare module \""));
    try std.testing.expectEqual(exports, std.mem.count(u8, emitted, "  export function "));
    for (zts.builtinModules) |binding| {
        try std.testing.expect(std.mem.find(u8, emitted, binding.specifier) != null);
    }
}

test "type defs project the classified zttp core surface" {
    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    generateTypeDefs(&aw.writer);
    const emitted = aw.written();
    try std.testing.expect(std.mem.find(u8, emitted, "type Proof<Value, Properties> = Value;") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "type Effects<Value, Ceiling> = Value;") != null);

    try std.testing.expect(std.mem.find(u8, emitted,
        \\declare module "zttp:core" {
        \\  type Nominal<Base extends Scalar, Identity extends symbol> =
    ) != null);
    try std.testing.expect(std.mem.find(u8, emitted, "  function nominal<T extends Nominal<Scalar, symbol>>(base: BaseOf<T>): T;") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "  function match<Value>(subject: Value): Matcher<Value, never>;") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "  function assert(condition: boolean): asserts condition;") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "  const P: {") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "  export { Nominal, nominal, match, assert, P };") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "export type Matcher") == null);
    try std.testing.expect(std.mem.find(u8, emitted, "export type Dict") == null);
    try std.testing.expect(std.mem.find(u8, emitted, "export type Bytes") == null);

    const core = zts.builtin_modules.fromSpecifier("zttp:core") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), core.type_exports.len);
    try std.testing.expectEqualStrings("Nominal", core.type_exports[0]);
    try std.testing.expectEqual(@as(usize, 4), core.intrinsic_exports.len);
}

test "binding signature parser rejects trailing type text" {
    const allocator = std.testing.allocator;
    var pool = zts.TypePool.init(allocator);
    defer pool.deinit(allocator);
    const valid = returnKindToTs(.boolean);
    try std.testing.expectEqual(pool.idx_boolean, zts.parseTypeText(&pool, allocator, valid));
    const malformed = try allocator.print("{s} junk", .{valid});
    defer allocator.free(malformed);
    try std.testing.expectEqual(zts.null_type_idx, zts.parseTypeText(&pool, allocator, malformed));
    try pool.ensureHealthy();
}

test "every ReturnKind spells a type the pool parses" {
    // The gate over the corpus can only see kinds some export declares. This
    // one runs over the enum itself, so a kind added without a `returnKindToTs`
    // row that parses is caught at the moment it is added rather than at the
    // moment an export first uses it - which is the window `.bytes` sits in
    // until `zttp:bytes` lands.
    const allocator = std.testing.allocator;
    var pool = zts.TypePool.init(allocator);
    defer pool.deinit(allocator);

    const kinds = std.enums.values(@import("zts").module_binding.ReturnKind);
    try std.testing.expect(kinds.len > 0);
    for (kinds) |kind| {
        const text = returnKindToTs(kind);
        const idx = zts.parseTypeText(&pool, allocator, text);
        try std.testing.expect(idx != zts.null_type_idx);
        if (kind != .unknown) {
            try std.testing.expect(pool.getTag(idx) != .t_unknown_type);
        }
    }

    // `.bytes` in particular resolves to the primitive rather than to a name
    // the checker would then have to look up and fail to find.
    const bytes_idx = zts.parseTypeText(&pool, allocator, returnKindToTs(.bytes));
    try std.testing.expectEqual(pool.idx_bytes, bytes_idx);
    try std.testing.expect(pool.firstUnresolvedName(bytes_idx) == null);
}

test "frozen signature corpus: every export types, with no fallback to unknown" {
    const allocator = std.testing.allocator;
    var members: usize = 0;
    _ = try signatureCorpusDigest(allocator, &members);
    // The floor again, on the unit this test actually iterates: a member count
    // of zero would pass the assertions inside for the same empty reason.
    try std.testing.expect(members > 0);
}

test "frozen signature corpus: digests are stable and match the committed pin" {
    const allocator = std.testing.allocator;
    var first_members: usize = 0;
    var second_members: usize = 0;
    const first = try signatureCorpusDigest(allocator, &first_members);
    const second = try signatureCorpusDigest(allocator, &second_members);
    try std.testing.expectEqual(first_members, second_members);
    try std.testing.expectEqualSlices(u8, &first, &second);

    var hex: [64]u8 = undefined;
    const digits = "0123456789abcdef";
    for (first, 0..) |byte, i| {
        hex[i * 2] = digits[byte >> 4];
        hex[i * 2 + 1] = digits[byte & 0x0f];
    }
    try std.testing.expectEqualStrings(frozen_signature_digest, &hex);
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

/// `true` when the emitted `.d.ts` holds `line` exactly.
fn typeDefsContain(line: []const u8) !bool {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    generateTypeDefs(&aw.writer);
    return std.mem.find(u8, aw.written(), line) != null;
}

test "type defs: a Result whose runtime error is a record declares an unknown error" {
    try std.testing.expect(try typeDefsContain("  export function parseJson(arg0: string): { ok: boolean; value?: unknown; error?: unknown; errors?: unknown };\n"));
}

// The runtime reads `status` from a helper init and sends no other member, and
// the type checker refuses every other member (ZTS203).
test "type defs: a Response init declares status and no other member" {
    try std.testing.expect(try typeDefsContain("interface ResponseInit {\n  status?: number;\n  headers?: Record<string, string>;\n}\n"));
}

// `Response.rawJson` is a runtime helper (`http.zig` `responseRawJson`) that
// sends a JSON string as it is.
test "type defs: Response declares rawJson" {
    try std.testing.expect(try typeDefsContain("  static rawJson(json: string, init?: ResponseInit): Response;\n"));
}

test "type defs: a Result whose runtime error is a string message declares a string error" {
    try std.testing.expect(try typeDefsContain("export function jwtVerify(arg0: string, arg1: string, arg2?: string): { ok: boolean; value?: unknown; error?: string; errors?: unknown };\n"));
}
