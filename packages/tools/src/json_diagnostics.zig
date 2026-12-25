//! Structured JSON Diagnostic Output
//!
//! Converts parser and stable checker diagnostic projections into
//! machine-readable JSON for the compiler-in-the-loop workflow. `zts expert`
//! calls `zts check --json` and parses these diagnostics to fix handler code
//! using the `suggestion` field.
//!
//! Architecture: checker -> DiagnosticProjection -> JsonDiagnostic -> JSON

const std = @import("std");
const zts = @import("zts");
const parser = zts.parser;
const diagnostic_catalog = zts.DiagnosticCatalog;
const diagnostic_projection = zts.DiagnosticProjection;
const restrictionCatalog = zts.RestrictionCatalog;
const handler_contract = zts.handler_contract;
const writeJsonString = handler_contract.writeJsonString;

pub const IrView = zts.IrView;
pub const SourceLocation = parser.SourceLocation;
pub const ParseError = parser.ParseError;
pub const ErrorKind = parser.ErrorKind;

// -------------------------------------------------------------------------
// Structured diagnostic
// -------------------------------------------------------------------------

pub const JsonDiagnostic = struct {
    code: []const u8,
    severity: []const u8,
    message: []const u8,
    file: []const u8,
    line: u32,
    column: u32,
    /// Half-open byte span of the token the diagnostic points at, in the bytes
    /// the source digest covers. Zero and zero when the producer had no offset
    /// to report; `start == end` is a point, not a range.
    start_offset: u32 = 0,
    end_offset: u32 = 0,
    suggestion: ?[]const u8,
    /// Exact checker-owned repair intent for this diagnostic instance.
    repair_intent: ?zts.RepairIntent = null,
    /// True when `message` is a heap copy owned by this diagnostic (duped at
    /// capture time so it outlives the checker allocator that produced it).
    /// `deinit` frees it; static-string messages keep this false and are
    /// left untouched. See `fromCheckerDiagnostic`.
    message_owned: bool = false,
    /// True when `suggestion` is a heap copy owned by this diagnostic. A repair
    /// computed from an inferred row has to be built at diagnosis time, so it
    /// cannot be a static string like most suggestions are.
    suggestion_owned: bool = false,
    /// Result shape and subject name for a Result misuse. In-process only:
    /// `writeDiagnosticJson` does not write them. The subject is a heap copy
    /// owned by this diagnostic when `result_subject_owned`.
    result_shape: ?zts.ResultShape = null,
    result_subject: ?[]const u8 = null,
    result_subject_owned: bool = false,
    /// True when `file` is a heap copy owned by this diagnostic. A diagnostic
    /// about a dependency names a path that the module graph owns, and the graph
    /// is gone before the result is read.
    file_owned: bool = false,

    pub fn deinit(self: *JsonDiagnostic, allocator: std.mem.Allocator) void {
        if (self.file_owned) allocator.free(self.file);
        if (self.message_owned) allocator.free(self.message);
        if (self.suggestion_owned) {
            if (self.suggestion) |sug| allocator.free(sug);
        }
        if (self.result_subject_owned) {
            if (self.result_subject) |subject| allocator.free(subject);
        }
    }
};

/// An unexpected analyzer error refuses analysis. Allocation failure propagates.
pub fn fromAnalyzerError(allocator: std.mem.Allocator, file: []const u8, err: anyerror) !JsonDiagnostic {
    switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
    return .{
        .code = diagnostic_catalog.driverCode(.compiler_io_failure),
        .severity = "error",
        .message = try allocator.print("the analyzer stopped with error.{s}", .{@errorName(err)}),
        .message_owned = true,
        .file = file,
        .line = 1,
        .column = 1,
        .suggestion = "report the handler that triggers this error",
    };
}

pub fn fromSourceTypeFailure(
    allocator: std.mem.Allocator,
    source: []const u8,
    failure: zts.pipeline.SourceTypeFailure,
    file: []const u8,
) !JsonDiagnostic {
    const position = zts.SourceView.of(source).positionAtOffset(failure.start_offset);
    var diagnostic: JsonDiagnostic = .{
        .code = diagnostic_catalog.sourceTypeCode(failure.kind),
        .severity = "error",
        .message = undefined,
        .file = file,
        .line = position.line,
        .column = position.column,
        .start_offset = failure.start_offset,
        .end_offset = failure.end_offset,
        .suggestion = null,
    };
    switch (failure.kind) {
        .nominal_base_not_scalar => {
            diagnostic.message = "a nominal declaration carries scalar identity only";
            diagnostic.suggestion = "its base must be `string`, `number`, or `boolean`";
        },
        .nominal_argument_count => {
            diagnostic.message = try allocator.print(
                "wrong number of type arguments: expected 2, got {d}",
                .{failure.got},
            );
            diagnostic.message_owned = true;
            diagnostic.suggestion = "Give exactly two type arguments to Nominal.";
        },
        .nominal_brand_query => {
            diagnostic.message = "the second Nominal type argument must be a resolved unique-symbol brand query";
            diagnostic.suggestion = "Use `typeof brand` after an admitted unique-symbol brand declaration.";
        },
    }
    return diagnostic;
}

// -------------------------------------------------------------------------
// Diagnostic code mapping
// -------------------------------------------------------------------------

/// Parser error codes: ZTS0xx
fn parserErrorCode(kind: ErrorKind) []const u8 {
    return diagnostic_catalog.parserCode(kind);
}
// -------------------------------------------------------------------------
// Conversion helpers
// -------------------------------------------------------------------------

/// Extract suggestion from unsupported_feature, type_assertion, misplaced_default_arm, and too_many_parameters
/// parser errors. These follow the pattern: "'X' is not supported; use Y instead"
fn splitSuggestion(message: []const u8) struct { msg: []const u8, suggestion: ?[]const u8 } {
    if (std.mem.find(u8, message, "; ")) |sep| {
        return .{
            .msg = message[0..sep],
            .suggestion = message[sep + 2 ..],
        };
    }
    return .{ .msg = message, .suggestion = null };
}

pub fn fromParseError(err: ParseError, file: []const u8) JsonDiagnostic {
    const code = parserErrorCode(err.kind);

    if (err.kind == .unsupported_feature or err.kind == .type_assertion or err.kind == .misplaced_default_arm or err.kind == .too_many_parameters) {
        const parts = splitSuggestion(err.message);
        return .{
            .code = code,
            .severity = "error",
            .message = parts.msg,
            .file = file,
            .line = err.location.line,
            .column = err.location.column,
            .start_offset = err.location.span().start,
            .end_offset = err.location.span().end,
            .suggestion = parts.suggestion,
        };
    }

    return .{
        .code = code,
        .severity = "error",
        .message = err.message,
        .file = file,
        .line = err.location.line,
        .column = err.location.column,
        .start_offset = err.location.span().start,
        .end_offset = err.location.span().end,
        .suggestion = err.suggestion orelse err.expected,
    };
}

/// `fromParseError` with the message and suggestion copied into `allocator`.
///
/// A parse error borrows its text from the parser: a literal for most kinds,
/// the error list's own storage for a message that names a value (ZTS046 names
/// the code point). The parser is gone before the JSON is written, so a caller
/// that keeps the diagnostic past it copies and propagates `OutOfMemory` rather
/// than returning a dangling borrowed slice.
pub fn fromParseErrorOwned(
    allocator: std.mem.Allocator,
    err: ParseError,
    file: []const u8,
) error{OutOfMemory}!JsonDiagnostic {
    var diag = fromParseError(err, file);
    const owned_msg = try allocator.dupe(u8, diag.message);
    errdefer allocator.free(owned_msg);
    diag.message = owned_msg;
    diag.message_owned = true;
    if (diag.suggestion) |suggestion| {
        const owned_suggestion = try allocator.dupe(u8, suggestion);
        diag.suggestion = owned_suggestion;
        diag.suggestion_owned = true;
    }
    return diag;
}

/// Type-position admission error codes: ZTS041-ZTS043 (inside the parser
/// ZTS0xx range, which ends at ZTS040 plus ZTS044).
fn stripErrorCode(kind: zts.StripDiagnosticKind) []const u8 {
    return diagnostic_catalog.stripCode(kind);
}

/// Map a TypeScript admission rejection to a structured diagnostic so `--json`
/// consumers and the `zts expert` agent see a ZTS code, location, and
/// suggestion instead of a swallowed `error.StripFailed`.
pub fn fromStripError(diag: zts.StripDiagnostic, file: []const u8) JsonDiagnostic {
    const parts = splitSuggestion(diag.kind.message());
    return .{
        .code = stripErrorCode(diag.kind),
        .severity = "error",
        .message = parts.msg,
        .file = file,
        .line = diag.line,
        // Clamp instead of @intCast: a diagnostic past column 65535 (a minified
        // single-line bundle is one long line) would otherwise panic
        // `zttp check --json`.
        .column = @intCast(@min(diag.column, std.math.maxInt(u16))),
        .suggestion = parts.suggestion,
    };
}

pub fn fromAdmissionError(
    source: []const u8,
    diag: parser.type_syntax.AdmissionDiagnostic,
    file: []const u8,
) JsonDiagnostic {
    return fromStripError(stripDiagnosticFromAdmission(source, diag), file);
}

pub fn stripDiagnosticFromAdmission(
    source: []const u8,
    diag: parser.type_syntax.AdmissionDiagnostic,
) zts.StripDiagnostic {
    return zts.sourceDiagnosticFromAdmission(source, diag);
}

pub fn fromUnsupportedSourceExtension(file: []const u8) JsonDiagnostic {
    return .{
        .code = diagnostic_catalog.driverCode(.unsupported_source_extension),
        .severity = "error",
        .message = "source files must use the .ts extension",
        .file = file,
        .line = 1,
        .column = 1,
        .suggestion = "rename the handler to .ts",
    };
}

/// Convert a checker `Diagnostic` into a `JsonDiagnostic`, duping the message
/// into `allocator` at capture time.
///
/// Checker diagnostics build their `.message` with `allocPrint` on the
/// checker's own allocator (e.g. ZTS202/ZTS203 arg-count/arg-type detail),
/// which is torn down with the pipeline before the JSON is serialized. Without
/// this dupe the slice dangles and the `--json` / edit-simulate surface reads
/// freed bytes (0xaa in debug). `allocator.dupe` is safe for both heap and
/// static-string messages; the resulting copy is owned (`message_owned`) and
/// freed by `JsonDiagnostic.deinit`. Propagates `OutOfMemory` instead of
/// returning dangling borrowed slices.
pub fn fromCheckerDiagnostic(
    allocator: std.mem.Allocator,
    comptime source: diagnostic_projection.Source,
    diag: anytype,
    ir_view: IrView,
    file: []const u8,
) error{OutOfMemory}!?JsonDiagnostic {
    const projected = diagnostic_projection.project(source, diag, ir_view) orelse return null;
    const owned_msg = try allocator.dupe(u8, projected.message);
    errdefer allocator.free(owned_msg);
    // A suggestion built at diagnosis time (the first missing `match` case)
    // dies with the checker, like the message, so it is copied the same way.
    const owned_suggestion: ?[]u8 = if (projected.suggestion) |s| try allocator.dupe(u8, s) else null;
    errdefer if (owned_suggestion) |s| allocator.free(s);
    // The subject names an atom the checker frees, so it is copied like the message.
    const owned_subject: ?[]u8 = if (projected.result_subject) |s| try allocator.dupe(u8, s) else null;
    return .{
        .code = projected.code,
        .severity = projected.severity.label(),
        .message = owned_msg,
        .file = file,
        .line = projected.line,
        .column = projected.column,
        .start_offset = projected.start_offset,
        .end_offset = projected.end_offset,
        .suggestion = owned_suggestion,
        .repair_intent = projected.repair_intent,
        .message_owned = true,
        .suggestion_owned = owned_suggestion != null,
        .result_shape = projected.result_shape,
        .result_subject = owned_subject,
        .result_subject_owned = owned_subject != null,
    };
}

// -------------------------------------------------------------------------
// JSON serialization
// -------------------------------------------------------------------------

pub fn writeDiagnosticJson(writer: anytype, diag: *const JsonDiagnostic) !void {
    try writer.writeAll("{\"code\":");
    try writeJsonString(writer, diag.code);
    try writer.writeAll(",\"severity\":");
    try writeJsonString(writer, diag.severity);
    try writer.writeAll(",\"message\":");
    try writeJsonString(writer, diag.message);
    try writer.writeAll(",\"file\":");
    try writeJsonString(writer, diag.file);
    try writer.print(",\"line\":{d},\"column\":{d}", .{ diag.line, diag.column });
    if (diag.suggestion) |s| {
        try writer.writeAll(",\"suggestion\":");
        try writeJsonString(writer, s);
    } else {
        try writer.writeAll(",\"suggestion\":null");
    }
    // The typed repair primitive, when the rule has one. `JsonDiagnostic` has
    // carried it since the projection was written and this writer dropped it,
    // so `zts check --json` reported every repairable diagnostic as if it had
    // no repair - which is what an IDE or agent reads to decide whether a
    // mechanical fix exists.
    if (diag.repair_intent) |intent| {
        try writer.writeAll(",\"repair_intent\":");
        try writeJsonString(writer, intent.asString());
    } else {
        try writer.writeAll(",\"repair_intent\":null");
    }
    try writer.writeByte('}');
}

fn writeDiagnosticsArray(writer: anytype, diagnostics: []const JsonDiagnostic) !void {
    try writer.writeByte('[');
    for (diagnostics, 0..) |*diag, i| {
        if (i > 0) try writer.writeByte(',');
        try writeDiagnosticJson(writer, diag);
    }
    try writer.writeByte(']');
}

/// Emit success JSON with proof summary and optional warnings.
pub fn writeSuccessJson(
    writer: anytype,
    contract: ?*const zts.HandlerContract,
    diagnostics: []const JsonDiagnostic,
    proof_trace_json: ?[]const u8,
) !void {
    return writeProofEnvelopeJson(
        writer,
        true,
        contract,
        diagnostics,
        proof_trace_json,
    );
}

/// Emit error JSON with diagnostics array. When a contract exists, include the
/// same proof object as the success envelope so clients can inspect declared
/// specs that failed discharge while still treating the check as failed.
pub fn writeErrorJson(
    writer: anytype,
    contract: ?*const zts.HandlerContract,
    diagnostics: []const JsonDiagnostic,
    proof_trace_json: ?[]const u8,
) !void {
    return writeProofEnvelopeJson(
        writer,
        false,
        contract,
        diagnostics,
        proof_trace_json,
    );
}

fn writeProofEnvelopeJson(
    writer: anytype,
    success: bool,
    contract: ?*const zts.HandlerContract,
    diagnostics: []const JsonDiagnostic,
    proof_trace_json: ?[]const u8,
) !void {
    try writer.writeAll(if (success) "{\"success\":true" else "{\"success\":false");

    // Proof section from contract
    if (contract) |c| {
        try writer.writeAll(",\"proof\":{");

        // Env vars
        try writer.writeAll("\"env_vars\":[");
        for (c.env.literal.items, 0..) |v, i| {
            if (i > 0) try writer.writeByte(',');
            try writeJsonString(writer, v);
        }
        try writer.writeByte(']');

        // Outbound hosts
        try writer.writeAll(",\"outbound_hosts\":[");
        for (c.egress.endpoints.items, 0..) |h, i| {
            if (i > 0) try writer.writeByte(',');
            try writeJsonString(writer, h);
        }
        try writer.writeByte(']');

        // Virtual modules
        try writer.writeAll(",\"virtual_modules\":[");
        for (c.modules.items, 0..) |m, i| {
            if (i > 0) try writer.writeByte(',');
            try writeJsonString(writer, m);
        }
        try writer.writeByte(']');

        // Properties
        if (c.properties) |props| {
            try writer.writeAll(",\"properties\":{");
            try writer.print("\"retry_safe\":{},\"idempotent\":{},\"injection_safe\":{},\"deterministic\":{},\"read_only\":{},\"state_isolated\":{},\"fault_covered\":{},\"authenticated\":{}", .{
                props.retry_safe,
                props.idempotent,
                props.injection_safe,
                props.deterministic,
                props.read_only,
                props.state_isolated,
                props.fault_covered,
                props.authenticated,
            });
            try writer.writeByte('}');
        }

        // proofTrace: per-property reasoning for the proof card. Additive
        // sibling of `properties`; pre-rendered JSON object or omitted.
        if (proof_trace_json) |ptj| {
            try writer.writeAll(",\"proofTrace\":");
            try writer.writeAll(ptj);
        }

        // declared_specs: surface the effective active set so tools
        // (pi_specs_status) can read obligations
        // straight from the proof JSON.
        try writer.writeAll(",\"declared_specs\":[");
        for (c.declared_specs.items, 0..) |s, i| {
            if (i > 0) try writer.writeByte(',');
            try writeJsonString(writer, s);
        }
        try writer.writeByte(']');

        try writer.writeByte(',');
        try writeSpecAndCapsulesJson(writer, c);

        try writer.writeByte('}');
    }

    // Diagnostics follow the optional proof for both outcomes.
    try writer.writeAll(",\"diagnostics\":");
    try writeDiagnosticsArray(writer, diagnostics);

    try writer.writeAll("}\n");
}

/// Emit the `spec_diagnostics` array: handler `Proof<T, P>` discharge results
/// (ZTS500/501/502) plus helper capsule discharge and ZTS606. The `function`
/// key is present only on capsule diagnostics, attributing them to a helper.
fn writeSpecDiagnosticsJson(writer: anytype, items: anytype) !void {
    try writer.writeByte('[');
    for (items, 0..) |d, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"code\":");
        try writeJsonString(writer, diagnostic_catalog.specCode(d.kind));
        try writer.writeAll(",\"kind\":");
        try writeJsonString(writer, @tagName(d.kind));
        try writer.writeAll(",\"severity\":");
        try writeJsonString(writer, if (d.kind.severity() == .warn) "warning" else "error");
        try writer.writeAll(",\"spec_name\":");
        try writeJsonString(writer, d.spec_name);
        if (d.function) |func| {
            try writer.writeAll(",\"function\":");
            try writeJsonString(writer, func);
        }
        if (d.incompatible_module) |module_name| {
            try writer.writeAll(",\"incompatible_module\":");
            try writeJsonString(writer, module_name);
        }
        if (d.suggestion) |suggestion| {
            try writer.writeAll(",\"suggestion\":");
            try writeJsonString(writer, suggestion);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Emit `"spec_diagnostics":[...],"proofCapsules":[...]` with no leading
/// separator. Shared verbatim by the success and error envelopes.
fn writeSpecAndCapsulesJson(
    writer: anytype,
    c: *const zts.HandlerContract,
) !void {
    try writer.writeAll("\"spec_diagnostics\":");
    try writeSpecDiagnosticsJson(writer, c.spec_diagnostics.items);
    try writer.writeAll(",\"proofCapsules\":");
    try writeProofCapsulesJson(writer, c.function_capsules.items);
    try writer.writeAll(",\"effectCapsules\":");
    try writeEffectCapsulesJson(writer, c.function_effect_capsules.items);
    try writer.writeAll(",\"holes\":");
    try writeHolesJson(writer, c.holes.items);
}

/// Emit the `holes` array: every `hole()` call site with the type the
/// expression must produce, the capability budget still unspent, and the
/// properties its enclosing function has not discharged - what an expression
/// filling it has to satisfy, or at least not break.
///
/// Empty for a finished program. Published unconditionally rather than behind
/// a flag: an empty array costs a pair of brackets, and a consumer that has to
/// ask for the information twice is a consumer that will forget to.
pub fn writeHolesJson(writer: anytype, items: anytype) !void {
    try writer.writeByte('[');
    for (items, 0..) |hole, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"function\":");
        try writeJsonString(writer, hole.function);
        try writer.print(",\"line\":{d},\"column\":{d},\"expectedType\":", .{ hole.line, hole.column });
        try writeJsonString(writer, hole.expected_type);
        try writer.print(",\"budgetDeclared\":{},\"remainingBudget\":[", .{hole.budget_declared});
        for (hole.remaining_budget.items, 0..) |name, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, name);
        }
        try writer.writeAll("],\"undischarged\":[");
        for (hole.undischarged.items, 0..) |name, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, name);
        }
        try writer.writeAll("],\"inScope\":[");
        for (hole.in_scope.items, 0..) |b, j| {
            if (j > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, b.name);
            try writer.writeAll(",\"type\":");
            try writeJsonString(writer, b.type_name);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
    try writer.writeByte(']');
}

/// Emit the `proofCapsules` array: per-helper `Proof<...>` capsule discharge
/// summary, so an agent can read which helpers proved which properties
/// without re-running the compiler.
fn writeProofCapsulesJson(writer: anytype, items: anytype) !void {
    try writer.writeByte('[');
    for (items, 0..) |cap, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"function\":");
        try writeJsonString(writer, cap.function);
        try writer.print(",\"line\":{d},\"declared\":[", .{cap.line});
        for (cap.declared.items, 0..) |s, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, s);
        }
        try writer.print(
            "],\"proven\":{{\"total\":{},\"pure\":{},\"read_only\":{},\"deterministic\":{}}},\"discharged\":{}}}",
            .{ cap.proven_total, cap.proven_pure, cap.proven_read_only, cap.proven_deterministic, cap.discharged },
        );
    }
    try writer.writeByte(']');
}

/// Emit the `effectCapsules` array: per-helper `Effects<...>` capability
/// capsule discharge summary, so an agent can read each helper's declared
/// ceiling and inferred capability row without re-running the compiler.
fn writeEffectCapsulesJson(writer: anytype, items: anytype) !void {
    try writer.writeByte('[');
    for (items, 0..) |cap, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"function\":");
        try writeJsonString(writer, cap.function);
        try writer.print(",\"line\":{d},\"declared\":[", .{cap.line});
        for (cap.declared.items, 0..) |s, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, s);
        }
        try writer.writeAll("],\"inferred\":[");
        for (cap.inferred.items, 0..) |s, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, s);
        }
        try writer.print("],\"discharged\":{}}}", .{cap.discharged});
    }
    try writer.writeByte(']');
}

// -------------------------------------------------------------------------
// Module listing
// -------------------------------------------------------------------------

pub fn writeModulesJson(writer: anytype) !void {
    try writer.writeByte('[');
    for (zts.builtinModules, 0..) |binding, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"specifier\":");
        try writeJsonString(writer, binding.specifier);
        try writer.writeAll(",\"type_exports\":[");
        for (binding.type_exports, 0..) |name, j| {
            if (j > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, name);
            for (binding.type_declarations) |declaration| {
                if (!std.mem.eql(u8, declaration.name, name)) continue;
                try writer.writeAll(",\"typescript\":");
                try writeJsonString(writer, declaration.typescript);
                break;
            }
            try writer.writeByte('}');
        }
        try writer.writeAll("],\"intrinsic_exports\":[");
        for (binding.intrinsic_exports, 0..) |intrinsic, j| {
            if (j > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, intrinsic.name);
            try writer.writeAll(",\"kind\":");
            try writeJsonString(writer, @tagName(intrinsic.kind));
            if (intrinsic.typescript.len > 0) {
                try writer.writeAll(",\"typescript\":");
                try writeJsonString(writer, intrinsic.typescript);
            }
            try writer.writeByte('}');
        }
        try writer.writeAll("],\"exports\":[");
        for (binding.exports, 0..) |func, j| {
            if (j > 0) try writer.writeByte(',');
            try writeJsonString(writer, func.name);
        }
        // Parallel signatures array so the agent learns arity, parameter
        // types, and return type without trial-and-error round-trips.
        try writer.writeAll("],\"signatures\":[");
        for (binding.exports, 0..) |func, j| {
            if (j > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, func.name);
            const required_arg_count = func.required_arg_count orelse @as(u8, @intCast(@min(func.param_types.len, 255)));
            try writer.print(",\"arg_count\":{d},\"required_arg_count\":{d},\"params\":[", .{ func.arg_count, required_arg_count });
            for (func.param_types, 0..) |pt, k| {
                if (k > 0) try writer.writeByte(',');
                try writeJsonString(writer, pt.jsTypeName());
            }
            try writer.writeAll("],\"returns\":");
            try writeJsonString(writer, func.returns.jsTypeName());
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("]\n");
}

pub fn writeModulesText(writer: anytype) !void {
    for (zts.builtinModules) |binding| {
        try writer.print("{s}\n", .{binding.specifier});
        for (binding.type_exports) |name| {
            try writer.print("  type {s}\n", .{name});
        }
        for (binding.intrinsic_exports) |intrinsic| {
            try writer.print("  intrinsic {s} ({s})\n", .{ intrinsic.name, @tagName(intrinsic.kind) });
        }
        for (binding.exports) |func| {
            try writer.print("  {s}\n", .{func.name});
        }
    }
}

// -------------------------------------------------------------------------
// Features listing
// -------------------------------------------------------------------------

const FeatureStatus = enum {
    allowed,
    blocked,

    fn label(self: FeatureStatus) []const u8 {
        return switch (self) {
            .allowed => "allowed",
            .blocked => "blocked",
        };
    }
};

const Feature = struct {
    name: []const u8,
    status: FeatureStatus,
    alternative: ?[]const u8,
    /// Why the construct is forbidden. Required for `.blocked`, null for `.allowed`.
    blocked_reason: ?[]const u8 = null,
    /// Class of failure the cut prevents (e.g. "hidden exceptional control flow").
    /// Required for `.blocked`, null for `.allowed`.
    failure_class: ?[]const u8 = null,
    /// Proof the cut unlocks (e.g. "Result narrowing and exhaustive path enumeration").
    /// Required for `.blocked`, null for `.allowed`.
    proof_unlocked: ?[]const u8 = null,
};

/// Admitted surface forms. Not restrictions, so spec 12 does not cover them and
/// they stay a local table.
const allowed_features = [_]Feature{
    .{ .name = "const", .status = .allowed, .alternative = null },
    .{ .name = "let", .status = .allowed, .alternative = null },
    .{ .name = "function", .status = .allowed, .alternative = null },
    .{ .name = "arrow functions", .status = .allowed, .alternative = null },
    .{ .name = "spread/rest", .status = .allowed, .alternative = null },
    .{ .name = "if/else", .status = .allowed, .alternative = null },
    .{ .name = "for...of", .status = .allowed, .alternative = null },
    .{ .name = "ternary", .status = .allowed, .alternative = null },
    .{ .name = "optional chaining", .status = .allowed, .alternative = null },
    .{ .name = "nullish coalescing", .status = .allowed, .alternative = null },
    .{ .name = "match expression", .status = .allowed, .alternative = null },
    .{ .name = "assert statement", .status = .allowed, .alternative = null },
    .{ .name = "import/export", .status = .allowed, .alternative = null },
    .{ .name = "type annotations", .status = .allowed, .alternative = null },
    .{ .name = "type aliases", .status = .allowed, .alternative = null },
    .{ .name = "nominal", .status = .allowed, .alternative = null },
    .{ .name = "readonly fields", .status = .allowed, .alternative = null },
    .{ .name = "type guards (x is T)", .status = .allowed, .alternative = null },
    .{ .name = "template literal types", .status = .allowed, .alternative = null },
    // Admitted in phase 3 (spec 5.3). It is data, not an absence sentinel, and
    // it is permitted only where the declared type names it. Its row left the
    // restriction matrix in the same commit, so the blocked count fell to 19.
    .{ .name = "null", .status = .allowed, .alternative = null },
};

/// Refused surface forms, projected from the section-12 restriction matrix.
/// Spec 12 owns the rows; this file owns only the frozen v1 wire shape, so the
/// projection emits exactly the rows the v1 table published, in registry order,
/// with the registry's strings.
const blocked_features = blk: {
    var out: [restrictionCatalog.v1Count()]Feature = undefined;
    var n: usize = 0;
    for (restrictionCatalog.restrictions()) |entry| {
        const name = entry.v1_feature_name orelse continue;
        out[n] = .{
            .name = name,
            .status = .blocked,
            .alternative = entry.alternative,
            .blocked_reason = entry.note,
            .failure_class = entry.failure_class,
            .proof_unlocked = entry.proof_unlocked,
        };
        n += 1;
    }
    break :blk out;
};

const features = allowed_features ++ blocked_features;

/// The admitted surface forms, by name. The v2 `features` operation publishes
/// these beside the restriction matrix; the refused half comes from the
/// registry directly, so this is the only part of the v1 table it needs.
pub const allowed_feature_names = blk: {
    var out: [allowed_features.len][]const u8 = undefined;
    for (allowed_features, 0..) |f, i| out[i] = f.name;
    break :blk out;
};

// Comptime assertion: every blocked feature must populate `alternative`,
// `blocked_reason`, `failure_class`, and `proof_unlocked`. Allowed features
// must leave all four null. Drift causes a compile-time error.
comptime {
    for (features) |f| {
        switch (f.status) {
            .blocked => {
                if (f.alternative == null) @compileError("blocked feature missing alternative: " ++ f.name);
                if (f.blocked_reason == null) @compileError("blocked feature missing blocked_reason: " ++ f.name);
                if (f.failure_class == null) @compileError("blocked feature missing failure_class: " ++ f.name);
                if (f.proof_unlocked == null) @compileError("blocked feature missing proof_unlocked: " ++ f.name);
            },
            .allowed => {
                if (f.alternative != null) @compileError("allowed feature has alternative: " ++ f.name);
                if (f.blocked_reason != null) @compileError("allowed feature has blocked_reason: " ++ f.name);
                if (f.failure_class != null) @compileError("allowed feature has failure_class: " ++ f.name);
                if (f.proof_unlocked != null) @compileError("allowed feature has proof_unlocked: " ++ f.name);
            },
        }
    }
}

pub fn writeFeaturesJson(writer: anytype) !void {
    try writer.writeByte('[');
    for (features, 0..) |f, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try writeJsonString(writer, f.name);
        try writer.writeAll(",\"status\":");
        try writeJsonString(writer, f.status.label());
        try writer.writeAll(",\"alternative\":");
        try writeOptionalString(writer, f.alternative);
        try writer.writeAll(",\"blocked_reason\":");
        try writeOptionalString(writer, f.blocked_reason);
        try writer.writeAll(",\"failure_class\":");
        try writeOptionalString(writer, f.failure_class);
        try writer.writeAll(",\"proof_unlocked\":");
        try writeOptionalString(writer, f.proof_unlocked);
        try writer.writeByte('}');
    }
    try writer.writeAll("]\n");
}

pub fn writeFeaturesText(writer: anytype) !void {
    try writer.writeAll("Allowed:\n");
    for (features) |f| {
        if (f.status == .allowed) {
            try writer.print("  {s}\n", .{f.name});
        }
    }
    try writer.writeAll("\nBlocked:\n");
    for (features) |f| {
        if (f.status == .blocked) {
            if (f.alternative) |alt| {
                try writer.print("  {s} - {s}\n", .{ f.name, alt });
            } else {
                try writer.print("  {s}\n", .{f.name});
            }
        }
    }
}

fn writeOptionalString(writer: anytype, value: ?[]const u8) !void {
    if (value) |s| {
        try writeJsonString(writer, s);
    } else {
        try writer.writeAll("null");
    }
}

// -------------------------------------------------------------------------
// Restriction-to-proof table
//
// Same source-of-truth as the features list. The restrictions surface
// projects each blocked feature into a (failure_class, proof_unlocked,
// alternative) row, grouped either by proof or by failure class.
// -------------------------------------------------------------------------

/// View of a blocked feature for human-facing renderers (terminal diagnostic
/// frame). All fields are guaranteed non-null because they are
/// asserted at compile time on `.blocked` entries.
pub const RestrictionInfo = struct {
    name: []const u8,
    blocked_reason: []const u8,
    failure_class: []const u8,
    proof_unlocked: []const u8,
    alternative: []const u8,
};

/// Look up a blocked feature by the keyword the parser reports. Exact match
/// wins; on miss, falls back to substring match so `"switch"` finds
/// `"switch/case"` and `"do"` finds `"do...while"`. Returns null for allowed
/// features or unknown tokens.
pub fn lookupRestriction(name: []const u8) ?RestrictionInfo {
    for (features) |f| {
        if (f.status != .blocked) continue;
        if (std.mem.eql(u8, f.name, name)) return restrictionInfoFrom(f);
    }
    for (features) |f| {
        if (f.status != .blocked) continue;
        if (std.mem.find(u8, f.name, name) != null) return restrictionInfoFrom(f);
    }
    return null;
}

fn restrictionInfoFrom(f: Feature) RestrictionInfo {
    return .{
        .name = f.name,
        .blocked_reason = f.blocked_reason.?,
        .failure_class = f.failure_class.?,
        .proof_unlocked = f.proof_unlocked.?,
        .alternative = f.alternative.?,
    };
}

/// Extract the quoted feature keyword from a parser diagnostic message like
/// `"'var' is not supported; use 'let' or 'const' instead"`. Returns null when
/// the message does not start with a single-quoted token.
pub fn extractFeatureFromMessage(message: []const u8) ?[]const u8 {
    if (message.len < 2 or message[0] != '\'') return null;
    const end = std.mem.findScalarPos(u8, message, 1, '\'') orelse return null;
    return message[1..end];
}

pub const RestrictionGrouping = enum { proof, failure_class, none };

pub fn writeRestrictionsJson(writer: anytype) !void {
    try writer.writeByte('[');
    var first = true;
    for (features) |f| {
        if (f.status != .blocked) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.writeAll("{\"name\":");
        try writeJsonString(writer, f.name);
        try writer.writeAll(",\"alternative\":");
        try writeOptionalString(writer, f.alternative);
        try writer.writeAll(",\"blocked_reason\":");
        try writeOptionalString(writer, f.blocked_reason);
        try writer.writeAll(",\"failure_class\":");
        try writeOptionalString(writer, f.failure_class);
        try writer.writeAll(",\"proof_unlocked\":");
        try writeOptionalString(writer, f.proof_unlocked);
        try writer.writeByte('}');
    }
    try writer.writeAll("]\n");
}

pub fn writeRestrictionsText(writer: anytype, group_by: RestrictionGrouping) !void {
    switch (group_by) {
        .none => {
            try writer.writeAll("Restriction -> Failure class -> Proof unlocked\n\n");
            for (features) |f| {
                if (f.status != .blocked) continue;
                try writer.print("{s}\n", .{f.name});
                try writer.print("  reason:    {s}\n", .{f.blocked_reason.?});
                try writer.print("  failure:   {s}\n", .{f.failure_class.?});
                try writer.print("  proof:     {s}\n", .{f.proof_unlocked.?});
                try writer.print("  alternative: {s}\n\n", .{f.alternative.?});
            }
        },
        .proof => try writeGroupedBy(writer, .proof),
        .failure_class => try writeGroupedBy(writer, .failure_class),
    }
}

fn writeGroupedBy(writer: anytype, group_by: RestrictionGrouping) !void {
    const header = switch (group_by) {
        .proof => "Grouped by proof unlocked",
        .failure_class => "Grouped by failure class",
        .none => unreachable,
    };
    try writer.print("{s}\n\n", .{header});

    var seen_buf: [features.len][]const u8 = undefined;
    var seen_len: usize = 0;

    for (features) |f| {
        if (f.status != .blocked) continue;
        const key = switch (group_by) {
            .proof => f.proof_unlocked.?,
            .failure_class => f.failure_class.?,
            .none => unreachable,
        };
        if (containsKey(seen_buf[0..seen_len], key)) continue;
        seen_buf[seen_len] = key;
        seen_len += 1;

        try writer.print("{s}\n", .{key});
        for (features) |g| {
            if (g.status != .blocked) continue;
            const g_key = switch (group_by) {
                .proof => g.proof_unlocked.?,
                .failure_class => g.failure_class.?,
                .none => unreachable,
            };
            if (!std.mem.eql(u8, g_key, key)) continue;
            try writer.print("  - {s} (alternative: {s})\n", .{ g.name, g.alternative.? });
        }
        try writer.writeByte('\n');
    }
}

fn containsKey(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

fn writeMarkdownCell(writer: anytype, value: []const u8) !void {
    for (value) |byte| switch (byte) {
        '|' => try writer.writeAll("\\|"),
        '\n', '\r' => try writer.writeByte(' '),
        else => try writer.writeByte(byte),
    };
}

/// Emit the canonical `docs/restrictions-to-proofs.md` from the complete
/// restriction registry. `scripts/update-restrictions-doc.sh` owns the
/// generated file; the docs drift gate checks its row floor and membership.
pub fn writeRestrictionsMarkdown(writer: anytype) !void {
    try writer.writeAll(
        \\# Restrictions to Proofs
        \\
        \\Generated from `packages/zts/src/restriction_registry.zig` by
        \\`scripts/update-restrictions-doc.sh`. Do not edit this file manually.
        \\
        \\Each row pairs a refused construct with the boundary it protects.
        \\`zttp restrictions` prints the frozen version-1 rows. The version-2
        \\`restrictions` operation returns the complete registry.
        \\
        \\## Restrictions With A Named Proof
        \\
        \\| Restriction | Failure class prevented | Proof unlocked | Alternative |
        \\|-------------|-------------------------|----------------|-------------|
    );
    try writer.writeByte('\n');
    for (restrictionCatalog.restrictions()) |entry| {
        const name = entry.v1_feature_name orelse continue;
        try writer.writeAll("| `");
        try writeMarkdownCell(writer, name);
        try writer.writeAll("` | ");
        try writeMarkdownCell(writer, entry.failure_class.?);
        try writer.writeAll(" | ");
        try writeMarkdownCell(writer, entry.proof_unlocked.?);
        try writer.writeAll(" | ");
        try writeMarkdownCell(writer, entry.alternative.?);
        try writer.writeAll(" |\n");
    }
    try writer.writeAll(
        \\
        \\## Further Refused Forms
        \\
        \\These rows entered the matrix after the version-1 output froze, so they
        \\reach clients through the version-2 `restrictions` operation.
        \\
        \\| Restriction | Boundary protected | Nature | Enforced by |
        \\|-------------|--------------------|--------|-------------|
    );
    try writer.writeByte('\n');
    for (restrictionCatalog.restrictions()) |entry| {
        if (entry.v1_feature_name != null) continue;
        try writer.writeAll("| ");
        try writeMarkdownCell(writer, entry.feature);
        try writer.writeAll(" | ");
        try writeMarkdownCell(writer, entry.boundary);
        try writer.writeAll(" | `");
        try writeMarkdownCell(writer, entry.nature.label());
        try writer.writeAll("` | ");
        if (entry.enforced_by.len == 0) {
            try writer.writeAll("no diagnostic");
        } else {
            for (entry.enforced_by, 0..) |code, index| {
                if (index > 0) try writer.writeAll(", ");
                try writer.writeByte('`');
                try writeMarkdownCell(writer, code);
                try writer.writeByte('`');
            }
        }
        try writer.writeAll(" |\n");
    }
    try writer.writeAll(
        \\
        \\## Rows No Diagnostic Rejects
        \\
    );
    try writer.writeByte('\n');
    for (restrictionCatalog.restrictions()) |entry| {
        const note = entry.unenforced_note orelse continue;
        try writer.writeAll("- **");
        try writeMarkdownCell(writer, entry.feature);
        try writer.writeAll("** - ");
        try writeMarkdownCell(writer, note);
        try writer.writeByte('\n');
    }
    try writer.writeAll(
        \\
        \\## Why
        \\
        \\Per-restriction rationale, one sentence each.
        \\
    );
    try writer.writeByte('\n');
    for (restrictionCatalog.restrictions()) |entry| {
        try writer.writeAll("- **");
        try writeMarkdownCell(writer, entry.feature);
        try writer.writeAll("** - ");
        try writeMarkdownCell(writer, entry.note);
        try writer.writeByte('\n');
    }
}

// -------------------------------------------------------------------------
// Tests
// -------------------------------------------------------------------------

test "public proof writers omit proof without a contract" {
    const allocator = std.testing.allocator;

    var success: std.Io.Writer.Allocating = .init(allocator);
    defer success.deinit();
    try writeSuccessJson(&success.writer, null, &.{}, null);
    try std.testing.expectEqualStrings(
        "{\"success\":true,\"diagnostics\":[]}\n",
        success.written(),
    );

    var failure: std.Io.Writer.Allocating = .init(allocator);
    defer failure.deinit();
    try writeErrorJson(&failure.writer, null, &.{}, null);
    try std.testing.expectEqualStrings(
        "{\"success\":false,\"diagnostics\":[]}\n",
        failure.written(),
    );
}

test "public proof writers insert the proof trace as raw JSON" {
    const allocator = std.testing.allocator;
    var contract = handler_contract.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);

    const proof_trace_json = "{\"retry_safe\":\"declared\"}";

    var success: std.Io.Writer.Allocating = .init(allocator);
    defer success.deinit();
    try writeSuccessJson(
        &success.writer,
        &contract,
        &.{},
        proof_trace_json,
    );
    try std.testing.expectEqualStrings(
        "{\"success\":true,\"proof\":{\"env_vars\":[],\"outbound_hosts\":[],\"virtual_modules\":[],\"proofTrace\":{\"retry_safe\":\"declared\"},\"declared_specs\":[],\"spec_diagnostics\":[],\"proofCapsules\":[],\"effectCapsules\":[],\"holes\":[]},\"diagnostics\":[]}\n",
        success.written(),
    );

    var failure: std.Io.Writer.Allocating = .init(allocator);
    defer failure.deinit();
    try writeErrorJson(
        &failure.writer,
        &contract,
        &.{},
        proof_trace_json,
    );
    try std.testing.expectEqualStrings(
        "{\"success\":false,\"proof\":{\"env_vars\":[],\"outbound_hosts\":[],\"virtual_modules\":[],\"proofTrace\":{\"retry_safe\":\"declared\"},\"declared_specs\":[],\"spec_diagnostics\":[],\"proofCapsules\":[],\"effectCapsules\":[],\"holes\":[]},\"diagnostics\":[]}\n",
        failure.written(),
    );
}

test "splitSuggestion: unsupported feature message" {
    const result = splitSuggestion("'while' is not supported; use 'for-of' with a finite collection instead");
    try std.testing.expectEqualStrings("'while' is not supported", result.msg);
    try std.testing.expectEqualStrings("use 'for-of' with a finite collection instead", result.suggestion.?);
}

test "splitSuggestion: no semicolon" {
    const result = splitSuggestion("unexpected token");
    try std.testing.expectEqualStrings("unexpected token", result.msg);
    try std.testing.expect(result.suggestion == null);
}

test "parserErrorCode maps all kinds" {
    // Spot check a few
    try std.testing.expectEqualStrings("ZTS001", parserErrorCode(.unsupported_feature));
    try std.testing.expectEqualStrings("ZTS002", parserErrorCode(.unexpected_token));
    try std.testing.expectEqualStrings("ZTS037", parserErrorCode(.invalid_import));
}

test "DiagnosticProjection maps boolean checker codes" {
    try std.testing.expectEqualStrings("ZTS100", diagnostic_projection.code(.boolean, .condition_not_boolean));
    try std.testing.expectEqualStrings("ZTS105", diagnostic_projection.code(.type, .string_add));
}

test "DiagnosticProjection maps type checker codes" {
    try std.testing.expectEqualStrings("ZTS200", diagnostic_projection.code(.type, .type_mismatch));
    try std.testing.expectEqualStrings("ZTS202", diagnostic_projection.code(.type, .arg_count_mismatch));
}

test "DiagnosticProjection maps verifier codes" {
    try std.testing.expectEqualStrings("ZTS302", diagnostic_projection.code(.verifier, .missing_return_path));
    try std.testing.expectEqualStrings("ZTS303", diagnostic_projection.code(.verifier, .unchecked_result_value));
    try std.testing.expectEqualStrings("ZTS305", diagnostic_projection.code(.verifier, .unused_variable));
    try std.testing.expectEqualStrings("ZTS310", diagnostic_projection.code(.verifier, .module_scope_mutation));
}

test "fromParseError: unsupported feature extracts suggestion" {
    const err = ParseError{
        .kind = .unsupported_feature,
        .location = .{ .line = 23, .column = 3, .offset = 100 },
        .message = "'try/catch' is not supported; use Result types for error handling",
        .token_text = null,
        .expected = null,
    };
    const diag = fromParseError(err, "handler.ts");
    try std.testing.expectEqualStrings("ZTS001", diag.code);
    try std.testing.expectEqualStrings("error", diag.severity);
    try std.testing.expectEqualStrings("'try/catch' is not supported", diag.message);
    try std.testing.expectEqualStrings("handler.ts", diag.file);
    try std.testing.expectEqual(@as(u32, 23), diag.line);
    try std.testing.expectEqual(@as(u32, 3), diag.column);
    try std.testing.expectEqualStrings("use Result types for error handling", diag.suggestion.?);
}

test "fromParseError: a misplaced default arm is ZTS062 with a suggestion" {
    const err = ParseError{
        .kind = .misplaced_default_arm,
        .location = .{ .line = 7, .column = 5, .offset = 60 },
        .message = "a `default` arm must be the last arm of a match; move it after the `when` arms",
        .token_text = null,
        .expected = null,
    };
    const diag = fromParseError(err, "handler.ts");
    try std.testing.expectEqualStrings("ZTS062", diag.code);
    try std.testing.expectEqualStrings("a `default` arm must be the last arm of a match", diag.message);
    try std.testing.expectEqualStrings("move it after the `when` arms", diag.suggestion.?);
    try std.testing.expectEqual(@as(u32, 7), diag.line);
}

test "fromParseError: expected token uses expected field" {
    const err = ParseError{
        .kind = .expected_token,
        .location = .{ .line = 5, .column = 10, .offset = 40 },
        .message = "unexpected token",
        .token_text = null,
        .expected = "';'",
    };
    const diag = fromParseError(err, "handler.ts");
    try std.testing.expectEqualStrings("ZTS003", diag.code);
    try std.testing.expectEqualStrings("';'", diag.suggestion.?);
}

test "blocked features project from the restriction registry" {
    var blocked: usize = 0;
    for (features) |f| {
        if (f.status != .blocked) continue;
        blocked += 1;
        const entry = blk: {
            for (restrictionCatalog.restrictions()) |*e| {
                const name = e.v1_feature_name orelse continue;
                if (std.mem.eql(u8, name, f.name)) break :blk e;
            }
            std.debug.print("blocked feature {s} has no registry row\n", .{f.name});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(entry.note, f.blocked_reason.?);
        try std.testing.expectEqualStrings(entry.alternative.?, f.alternative.?);
        try std.testing.expectEqualStrings(entry.failure_class.?, f.failure_class.?);
        try std.testing.expectEqualStrings(entry.proof_unlocked.?, f.proof_unlocked.?);
    }
    // Nineteen since phase 3 admitted `null`. A row leaves this table only when
    // the language admits the form, which is visible in the diff and in
    // `restrictionMatrixHash`.
    try std.testing.expectEqual(@as(usize, 19), blocked);
    // Order is part of the frozen v1 wire shape: the registry's v1 rows come
    // out in registry order, after every allowed row.
    try std.testing.expectEqualStrings("switch/case", features[allowed_features.len].name);
    try std.testing.expectEqualStrings("namespace", features[features.len - 1].name);
}

test "writeRestrictionsJson includes canonical entries" {
    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeRestrictionsJson(&aw.writer);

    const written = aw.written();
    try std.testing.expect(std.mem.find(u8, written, "\"try/catch\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "Result narrowing") != null);
    try std.testing.expect(std.mem.find(u8, written, "async/await") != null);
    try std.testing.expect(std.mem.find(u8, written, "deterministic effect boundary") != null);
}

test "writeRestrictionsText grouped by proof clusters entries" {
    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeRestrictionsText(&aw.writer, .proof);

    const written = aw.written();
    try std.testing.expect(std.mem.find(u8, written, "Grouped by proof unlocked") != null);
    try std.testing.expect(std.mem.find(u8, written, "finite path enumeration and termination") != null);
}

test "writeRestrictionsMarkdown renders every restriction" {
    const allocator = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeRestrictionsMarkdown(&aw.writer);

    const written = aw.written();
    for (restrictionCatalog.restrictions()) |entry| {
        var expected_writer: std.Io.Writer.Allocating = .init(allocator);
        defer expected_writer.deinit();
        try writeMarkdownCell(&expected_writer.writer, entry.feature);
        const found = std.mem.find(u8, written, expected_writer.written()) != null;
        try std.testing.expect(found);
    }
    try std.testing.expect(std.mem.find(u8, written, "Do not edit this file manually") != null);
}

test "fromParseError maps the nesting limit to ZTS044" {
    const jd = fromParseError(.{
        .kind = .nesting_too_deep,
        .message = "statements nest too deeply",
        .token_text = null,
        .expected = null,
        .location = .{ .line = 2, .column = 5, .offset = 0 },
    }, "handler.ts");
    try std.testing.expectEqualStrings("ZTS044", jd.code);
}

test "every diagnostic code names exactly one diagnostic" {
    // ZTS041 once named both the parser's nesting limit and the stripper's
    // `any` rejection, so a client could not tell which one it had received.
    // Walk every mapper and fail on any code two kinds share.
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer seen.deinit(std.testing.allocator);

    for (diagnostic_projection.allCodes()) |entry| {
        if (seen.get(entry.code)) |owner| {
            std.debug.print("{s} names both {s} and {s}\n", .{ entry.code, owner, entry.kind });
            return error.DuplicateDiagnosticCode;
        }
        try seen.put(std.testing.allocator, entry.code, entry.kind);
    }

    // One code may be reached from two kinds only when the two name the SAME
    // fault at different stages, so a client reading the code learns the same
    // thing either way and needs no way to tell them apart. Each pair is listed
    // here with the fault it names; anything unlisted still fails.
    //
    // `unterminated_string`: type-position admission and runtime parsing both
    // report ZTS008 for the same unterminated literal.
    // `nesting_too_deep`: type syntax and expression syntax both report ZTS044.
    // `type_argument_count_mismatch` and `type_argument_count`: the type checker and the
    // parser-tier check of a reference to a declared type both report ZTS210 for a wrong type argument count.
    // `type_assertion` and `as_assertion`: the parser's refusal of `<T>x` and the
    // admission of `x as T` both report ZTS042 for a type assertion.
    // Intrinsic references are source-profile refusals, like unsupported parser forms (ZTS001).
    const shared_codes = [_]struct { code: []const u8, kinds: [2][]const u8 }{
        .{ .code = "ZTS001", .kinds = .{ "unsupported_intrinsic_reference", "unsupported_feature" } },
        .{ .code = "ZTS001", .kinds = .{ "unsupported_intrinsic_reference", "legacy_structural_declaration" } },
        .{ .code = "ZTS001", .kinds = .{ "unsupported_intrinsic_reference", "legacy_nominal_declaration" } },
        .{ .code = "ZTS001", .kinds = .{ "unsupported_intrinsic_reference", "legacy_match_expression" } },
        .{ .code = "ZTS001", .kinds = .{ "unsupported_intrinsic_reference", "legacy_assert_statement" } },
        .{ .code = "ZTS008", .kinds = .{ "unterminated_string", "unterminated_string" } },
        .{ .code = "ZTS042", .kinds = .{ "type_assertion", "as_assertion" } },
        .{ .code = "ZTS044", .kinds = .{ "nesting_too_deep", "nesting_too_deep" } },
        .{ .code = "ZTS210", .kinds = .{ "type_argument_count_mismatch", "type_argument_count" } },
    };

    var shared_used: [shared_codes.len]bool = @splat(false);

    const mappers = .{
        .{ ErrorKind, parserErrorCode },
        .{ zts.StripDiagnosticKind, stripErrorCode },
    };

    inline for (mappers) |mapper| {
        const Kind = mapper[0];
        const codeOf = mapper[1];
        inline for (@typeInfo(Kind).@"enum".field_names) |field| {
            const kind: Kind = @fromBackingInt(@intCast(@backingInt(@field(Kind, field))));
            const code = codeOf(kind);
            if (seen.get(code)) |owner| {
                var allowed = false;
                for (shared_codes, 0..) |shared, idx| {
                    if (!std.mem.eql(u8, shared.code, code)) continue;
                    // Both sides of the pair must match, so a listed code does
                    // not become a hole any future kind can slip through.
                    if (std.mem.eql(u8, shared.kinds[0], owner) and
                        std.mem.eql(u8, shared.kinds[1], field))
                    {
                        allowed = true;
                        shared_used[idx] = true;
                    }
                }
                if (!allowed) {
                    std.debug.print("{s} names both {s} and {s}\n", .{ code, owner, field });
                    return error.DuplicateDiagnosticCode;
                }
            } else {
                try seen.put(std.testing.allocator, code, field);
            }
        }
    }

    // The floor under the allowance: every listed pair must actually be a
    // sharing that happens, or the list is a hole nothing closes.
    for (shared_used) |used| {
        try std.testing.expect(used);
    }
}

test "fromStripError maps any-type to ZTS041 with a suggestion" {
    const diag = zts.StripDiagnostic{ .line = 3, .column = 12, .kind = .any_type };
    const jd = fromStripError(diag, "handler.ts");
    try std.testing.expectEqualStrings("ZTS041", jd.code);
    try std.testing.expectEqualStrings("error", jd.severity);
    try std.testing.expectEqualStrings("handler.ts", jd.file);
    try std.testing.expectEqual(@as(u32, 3), jd.line);
    try std.testing.expectEqual(@as(u32, 12), jd.column);
    try std.testing.expect(jd.suggestion != null);
}

test "fromStripError maps as and satisfies to distinct codes" {
    const as_jd = fromStripError(.{ .line = 1, .column = 1, .kind = .as_assertion }, "h.ts");
    try std.testing.expectEqualStrings("ZTS042", as_jd.code);
    const sat_jd = fromStripError(.{ .line = 1, .column = 1, .kind = .satisfies_assertion }, "h.ts");
    try std.testing.expectEqualStrings("ZTS043", sat_jd.code);
}

test "admission diagnostics preserve byte coordinates and static text" {
    const source = "é\r\n  any";
    const diagnostic = fromAdmissionError(source, .{
        .kind = .any_type,
        .span = .{ .start = 6, .end = 9 },
    }, "handler.ts");
    try std.testing.expectEqualStrings("ZTS041", diagnostic.code);
    try std.testing.expectEqualStrings("error", diagnostic.severity);
    try std.testing.expectEqualStrings("handler.ts", diagnostic.file);
    try std.testing.expectEqual(@as(u32, 2), diagnostic.line);
    try std.testing.expectEqual(@as(u32, 3), diagnostic.column);
    try std.testing.expectEqualStrings("'any' type is not supported", diagnostic.message);
    try std.testing.expectEqualStrings(
        "use specific types (string, number, a record type) or union types instead",
        diagnostic.suggestion.?,
    );
    try std.testing.expectEqual(@as(u32, 0), diagnostic.start_offset);
    try std.testing.expectEqual(@as(u32, 0), diagnostic.end_offset);
    try std.testing.expect(!diagnostic.message_owned);
    try std.testing.expect(!diagnostic.suggestion_owned);
    try std.testing.expect(diagnostic.repair_intent == null);

    const first_line = fromAdmissionError("é\r any", .{
        .kind = .any_type,
        .span = .{ .start = 4, .end = 7 },
    }, "handler.ts");
    try std.testing.expectEqual(@as(u32, 1), first_line.line);
    try std.testing.expectEqual(@as(u32, 5), first_line.column);
}

test "admission diagnostics retain the column clamp" {
    const offset = @as(usize, std.math.maxInt(u16)) + 1;
    const source = try std.testing.allocator.alloc(u8, offset + 3);
    defer std.testing.allocator.free(source);
    @memset(source[0..offset], ' ');
    @memcpy(source[offset..], "any");
    const diagnostic = fromAdmissionError(source, .{
        .kind = .any_type,
        .span = .{ .start = @intCast(offset), .end = @intCast(source.len) },
    }, "handler.ts");
    try std.testing.expectEqual(@as(u32, 1), diagnostic.line);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u16)), diagnostic.column);
}

test "unsupported source extensions have one exact repair" {
    const diagnostic = fromUnsupportedSourceExtension("handler.js");
    try std.testing.expectEqualStrings("ZTS052", diagnostic.code);
    try std.testing.expectEqualStrings("handler.js", diagnostic.file);
    try std.testing.expectEqualStrings(
        "rename the handler to .ts",
        diagnostic.suggestion.?,
    );
}

test "admission diagnostics preserve explicit presentation before column clamping" {
    const source = "é\r any";
    const explicit = fromAdmissionError(source, .{
        .kind = .any_type,
        .span = .{ .start = 4, .end = 7 },
        .presentation = .{ .line = 1, .column = 3 },
    }, "handler.ts");
    try std.testing.expectEqual(@as(u32, 1), explicit.line);
    try std.testing.expectEqual(@as(u32, 3), explicit.column);
    const outside = fromAdmissionError(source, .{
        .kind = .any_type,
        .span = .{ .start = 4, .end = 7 },
        .presentation = .{ .line = 7, .column = std.math.maxInt(u32) },
    }, "handler.ts");
    try std.testing.expectEqual(@as(u32, 7), outside.line);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u16)), outside.column);
    try std.testing.expectEqual(@as(u32, 0), outside.start_offset);
    try std.testing.expectEqual(@as(u32, 0), outside.end_offset);
}

test "human admission projection preserves full guidance and wide coordinates" {
    const source = "";
    const diagnostic = stripDiagnosticFromAdmission(source, .{
        .kind = .optional_parameter,
        .span = .{ .start = 0, .end = 0 },
        .presentation = .{ .line = 7, .column = 70_000 },
    });
    try std.testing.expectEqual(@as(u32, 7), diagnostic.line);
    try std.testing.expectEqual(@as(u32, 70_000), diagnostic.column);
    try std.testing.expectEqualStrings(zts.StripDiagnosticKind.optional_parameter.message(), diagnostic.kind.message());
    try std.testing.expect(std.mem.find(u8, diagnostic.kind.message(), "; ") != null);
}

test "fromParseErrorOwned propagates OutOfMemory cleanly without returning borrowed slices" {
    const err_val: ParseError = .{
        .kind = .nesting_too_deep,
        .message = "statements nest too deeply",
        .token_text = null,
        .expected = "reduce nesting",
        .location = .{ .line = 2, .column = 5, .offset = 0 },
    };
    const Helper = struct {
        fn run(allocator: std.mem.Allocator, parse_err: ParseError) !void {
            var diag = try fromParseErrorOwned(allocator, parse_err, "handler.ts");
            defer diag.deinit(allocator);
            try std.testing.expect(diag.message_owned);
            try std.testing.expect(diag.suggestion_owned);
            try std.testing.expectEqualStrings("statements nest too deeply", diag.message);
            try std.testing.expectEqualStrings("reduce nesting", diag.suggestion.?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Helper.run, .{err_val});
}
