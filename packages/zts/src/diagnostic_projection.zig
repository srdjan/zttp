//! Stable, borrowed projection of checker diagnostics for presentation layers.
//!
//! Consumers select the producer with `Source` instead of importing the five
//! checker-specific diagnostic types. The projection owns nothing; callers
//! that retain a message beyond the checker lifetime must copy it.

const std = @import("std");
const bool_checker = @import("bool_checker.zig");
const counterexample = @import("counterexample.zig");
const diagnostic_catalog = @import("diagnostic_catalog.zig");
const flow_checker = @import("flow_checker.zig");
const handler_verifier = @import("handler_verifier.zig");
const result_use = @import("result_use.zig");
const strict_checker = @import("strict_checker.zig");
const type_checker = @import("type_checker.zig");
const RepairIntent = @import("repair_intent.zig").RepairIntent;
const SourceLocation = @import("zts-engine").parser.SourceLocation;
const ParseError = @import("zts-engine").parser.ParseError;
const SourceView = @import("zts-base").source_diagnostics.SourceView;

pub const Source = enum {
    boolean,
    flow,
    verifier,
    strict,
    type,
};

pub const Severity = enum {
    err,
    warning,
    advisory,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .advisory => "advisory",
        };
    }
};

pub const Diagnostic = struct {
    code: []const u8,
    severity: Severity,
    message: []const u8,
    line: u32,
    column: u32,
    /// Half-open byte span of the token this diagnostic points at, in the
    /// bytes the source digest covers. `start == end` means the producer's
    /// location carried no extent (a synthetic or fallback position), and is
    /// reported as a point rather than padded to a width nothing measured.
    start_offset: u32,
    end_offset: u32,
    suggestion: ?[]const u8,
    /// Exact intent chosen by the producer for this diagnostic instance.
    /// This may be null even when the static rule has a possible repair: the
    /// producer owns instance-specific preconditions such as purity and closed
    /// object shape.
    repair_intent: ?RepairIntent,
    /// Result shape the producer recognised, with the Result binding it names.
    /// Borrowed from the checker atom table like `message`.
    result_shape: ?result_use.ResultShape = null,
    result_subject: ?[]const u8 = null,
};

pub const CodeEntry = struct {
    source: Source,
    kind: []const u8,
    code: []const u8,
};

pub const FlowWitness = struct {
    property: counterexample.PropertyTag,
    line: u32,
    column: u32,
    summary: []const u8,
    constraints: []const counterexample.WitnessConstraint,
    io_calls: []const counterexample.TrackedIoCall,
};

pub fn code(comptime source: Source, kind: anytype) []const u8 {
    return switch (source) {
        .boolean => booleanCode(kind),
        .flow => flowCode(kind),
        .verifier => verifierCode(kind),
        .strict => strictCode(kind),
        .type => typeCode(kind),
    };
}

pub fn project(comptime source: Source, diagnostic: anytype, ir_view: anytype) ?Diagnostic {
    const location = locationOf(source, diagnostic, ir_view) orelse return null;
    const bytes = location.span();
    return .{
        .code = code(source, diagnostic.kind),
        .severity = projectSeverity(source, diagnostic.severity),
        .message = diagnostic.message,
        .line = location.line,
        .column = location.column,
        .start_offset = bytes.start,
        .end_offset = bytes.end,
        .suggestion = diagnostic.help,
        .repair_intent = projectRepairIntent(source, diagnostic),
        .result_shape = projectResultShape(source, diagnostic),
        .result_subject = projectResultSubject(source, diagnostic),
    };
}

/// Where a diagnostic points: its node, or the type declaration that a type
/// diagnostic names.
pub fn locationOf(comptime source: Source, diagnostic: anytype, ir_view: anytype) @TypeOf(ir_view.getLoc(diagnostic.node)) {
    return switch (source) {
        .type => diagnostic.declared_at orelse ir_view.getLoc(diagnostic.node),
        .boolean, .flow, .verifier, .strict => ir_view.getLoc(diagnostic.node),
    };
}

fn projectResultShape(comptime source: Source, diagnostic: anytype) ?result_use.ResultShape {
    return switch (source) {
        .boolean, .strict, .type, .verifier => diagnostic.result_shape,
        .flow => null,
    };
}

fn projectResultSubject(comptime source: Source, diagnostic: anytype) ?[]const u8 {
    return switch (source) {
        .boolean, .strict, .type => diagnostic.result_subject,
        .flow, .verifier => null,
    };
}

fn projectRepairIntent(comptime source: Source, diagnostic: anytype) ?RepairIntent {
    return switch (source) {
        .flow, .verifier, .strict, .type => diagnostic.repair_intent,
        .boolean => null,
    };
}

fn projectSeverity(comptime source: Source, severity: anytype) Severity {
    return switch (source) {
        .strict => switch (severity) {
            .err => .err,
            .warning => .warning,
            .advisory => .advisory,
        },
        .boolean, .flow, .verifier, .type => switch (severity) {
            .err => .err,
            .warning => .warning,
        },
    };
}

pub fn allCodes() []const CodeEntry {
    return &all_codes;
}

pub fn projectFlowWitness(diagnostic: anytype, ir_view: anytype) ?FlowWitness {
    const property = flow_checker.propertyTagForKind(diagnostic.kind) orelse return null;
    const location = ir_view.getLoc(diagnostic.node) orelse return null;
    const constraints: []const counterexample.WitnessConstraint =
        if (diagnostic.witness) |witness| witness.path_constraints else &.{};
    const io_calls: []const counterexample.TrackedIoCall =
        if (diagnostic.witness) |witness| witness.io_calls else &.{};
    return .{
        .property = property,
        .line = location.line,
        .column = location.column,
        .summary = diagnostic.message,
        .constraints = constraints,
        .io_calls = io_calls,
    };
}

/// The scope word a checker's human diagnostics start with: the producer name for the verifier,
/// the strict checker, and the type checker, and nothing for the boolean and flow checkers.
pub fn scopeText(source: Source) []const u8 {
    return switch (source) {
        .boolean, .flow => "",
        .verifier => "verify ",
        .strict => "strict ",
        .type => "type ",
    };
}

/// Render one projected diagnostic through `SourceView.writeDiagnostic`: the scope word, the
/// severity word, `[code]`, the message, the `-->` location, the source block, and the help line.
pub fn writeProjected(view: SourceView, source: Source, projected: Diagnostic, writer: anytype) !void {
    try view.writeDiagnostic(.{
        .scope = scopeText(source),
        .severity = projected.severity.label(),
        .code = projected.code,
        .message = projected.message,
        .line = projected.line,
        .column = projected.column,
        .start_offset = projected.start_offset,
        .end_offset = projected.end_offset,
        .help = projected.suggestion,
    }, writer);
}

/// Render every diagnostic one checker produced, in order. A diagnostic whose node has no IR
/// location is skipped, as `project` returns null for it.
pub fn writeAll(comptime source: Source, view: SourceView, diagnostics: anytype, ir_view: anytype, writer: anytype) !void {
    for (diagnostics) |diagnostic| {
        const projected = project(source, diagnostic, ir_view) orelse continue;
        try writeProjected(view, source, projected, writer);
    }
}

/// Render one parse error for a human through the same renderer the checkers
/// use: the ZTS code, `file:line:column`, the source line, and an underline
/// under the token the parser stopped at. `view` is the prepared source's
/// `sourceView()`, so the position is the author's file and not the stripped
/// text that was parsed.
pub fn writeParseError(view: SourceView, parse_error: ParseError, writer: anytype) !void {
    const span = parse_error.location.span();
    try view.writeDiagnostic(.{
        .severity = "error",
        .code = diagnostic_catalog.parserCode(parse_error.kind),
        .message = parse_error.message,
        .line = parse_error.location.line,
        .column = parse_error.location.column,
        .start_offset = span.start,
        .end_offset = span.end,
        .expected = parse_error.expected,
        .found = parse_error.token_text,
        .help = parse_error.suggestion,
    }, writer);
}

/// Render every parse error in `errors`, in the order the parser recorded them.
pub fn writeParseErrors(view: SourceView, errors: []const ParseError, writer: anytype) !void {
    for (errors) |parse_error| try writeParseError(view, parse_error, writer);
}

/// `writeParseErrors` into a string that the caller owns.
pub fn renderParseErrors(allocator: std.mem.Allocator, view: SourceView, errors: []const ParseError) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeParseErrors(view, errors, &aw.writer);
    return aw.toOwnedSlice();
}

fn booleanCode(kind: bool_checker.DiagnosticKind) []const u8 {
    return diagnostic_catalog.booleanCode(kind);
}

fn typeCode(kind: type_checker.DiagnosticKind) []const u8 {
    return diagnostic_catalog.typeCode(kind);
}

fn verifierCode(kind: handler_verifier.DiagnosticKind) []const u8 {
    return diagnostic_catalog.verifierCode(kind);
}

fn flowCode(kind: flow_checker.DiagnosticKind) []const u8 {
    return diagnostic_catalog.flowCode(kind);
}

fn strictCode(kind: strict_checker.DiagnosticKind) []const u8 {
    return diagnostic_catalog.strictCode(kind);
}

fn Kind(comptime source: Source) type {
    return switch (source) {
        .boolean => bool_checker.DiagnosticKind,
        .flow => flow_checker.DiagnosticKind,
        .verifier => handler_verifier.DiagnosticKind,
        .strict => strict_checker.DiagnosticKind,
        .type => type_checker.DiagnosticKind,
    };
}

const code_count = blk: {
    var count: usize = 0;
    for (@typeInfo(Source).@"enum".field_names) |source_field| {
        const source: Source = @fromBackingInt(@intCast(@backingInt(@field(Source, source_field))));
        count += @typeInfo(Kind(source)).@"enum".field_names.len;
    }
    break :blk count;
};

const all_codes: [code_count]CodeEntry = blk: {
    var entries: [code_count]CodeEntry = undefined;
    var index: usize = 0;
    for (@typeInfo(Source).@"enum".field_names) |source_field| {
        const source: Source = @fromBackingInt(@intCast(@backingInt(@field(Source, source_field))));
        const DiagnosticKind = Kind(source);
        for (@typeInfo(DiagnosticKind).@"enum".field_names) |kind_field| {
            const kind: DiagnosticKind = @fromBackingInt(@intCast(@backingInt(@field(DiagnosticKind, kind_field))));
            entries[index] = .{
                .source = source,
                .kind = kind_field,
                .code = code(source, kind),
            };
            index += 1;
        }
    }
    break :blk entries;
};

test "checker diagnostic codes are globally unique" {
    // 65 after removing the two legacy match advisories.
    // 67 with the typed intrinsic-reference refusal (ZTS001).
    // 66 with the non-iterable loop kind (ZTS218, Decision 25). It was 65 with
    // the strict top-level initializer rule (ZTS630) in place.
    // 64 with the function-value binding kind (ZTS217, Decision 20). It was
    // 63 after the ZTS608 and ZTS609 kinds went: the parser refuses what they
    // named with ZTS072, a parser-band code. Before that it was 65. It was 64
    // with the redundant-arm kind (ZTS216); it was 63 after three more dead
    // verifier variants went - spec_not_discharged,
    // spec_incompatible_with_import and spec_unknown_name, which named
    // ZTS500/501/502 while `spec_discharge.zig` emitted those codes through
    // `contract_types.SpecDiagnostic.Kind` and nothing constructed these. That
    // is the same class as the ZTS300/ZTS301/ZTS307 removal this count last
    // moved for, and it survived longer because the codes were live: a
    // coverage gate keyed on `rule.code` is permanently satisfied by the real
    // producer. `scripts/check-diagnostic-producers.sh` now asks the other
    // question - does anything CONSTRUCT the variant.
    //
    // The count is here so a projection that silently stops enumerating a
    // checker cannot pass the uniqueness loop below over a shorter list; it
    // moves whenever a checker's kind set does.
    try std.testing.expectEqual(@as(usize, 66), allCodes().len);

    var seen: std.StringHashMapUnmanaged(CodeEntry) = .empty;
    defer seen.deinit(std.testing.allocator);

    for (allCodes()) |entry| {
        if (seen.get(entry.code)) |owner| {
            std.debug.print(
                "{s} names both {s}.{s} and {s}.{s}\n",
                .{ entry.code, @tagName(owner.source), owner.kind, @tagName(entry.source), entry.kind },
            );
            return error.DuplicateDiagnosticCode;
        }
        try seen.put(std.testing.allocator, entry.code, entry);
    }
}

test "project returns a borrowed diagnostic with source location" {
    const FakeIrView = struct {
        fn getLoc(_: @This(), node: u32) ?SourceLocation {
            if (node != 7) return null;
            return .{ .line = 11, .column = 13, .offset = 40, .end_offset = 43 };
        }
    };
    const diagnostic: bool_checker.Diagnostic = .{
        .severity = .warning,
        .kind = .tautological_comparison,
        .node = 7,
        .message = "comparison is constant",
        .help = "remove the comparison",
    };

    const projected = project(.boolean, diagnostic, FakeIrView{}).?;
    try std.testing.expectEqualStrings("ZTS107", projected.code);
    try std.testing.expectEqual(Severity.warning, projected.severity);
    try std.testing.expectEqualStrings("comparison is constant", projected.message);
    try std.testing.expectEqual(@as(u32, 11), projected.line);
    try std.testing.expectEqual(@as(u32, 13), projected.column);
    try std.testing.expectEqual(@as(u32, 40), projected.start_offset);
    try std.testing.expectEqual(@as(u32, 43), projected.end_offset);
    try std.testing.expectEqualStrings("remove the comparison", projected.suggestion.?);

    var missing = diagnostic;
    missing.node = 8;
    try std.testing.expect(project(.boolean, missing, FakeIrView{}) == null);
}

test "projectFlowWitness isolates persistence inputs" {
    const Location = struct { line: u32, column: u32 };
    const FakeIrView = struct {
        fn getLoc(_: @This(), node: u32) ?Location {
            if (node != 9) return null;
            return .{ .line = 17, .column = 4 };
        }
    };
    const diagnostic: flow_checker.Diagnostic = .{
        .severity = .err,
        .kind = .secret_in_response,
        .node = 9,
        .message = "secret reaches response",
        .help = "redact the value",
    };

    const projected = projectFlowWitness(diagnostic, FakeIrView{}).?;
    try std.testing.expectEqual(counterexample.PropertyTag.no_secret_leakage, projected.property);
    try std.testing.expectEqual(@as(u32, 17), projected.line);
    try std.testing.expectEqual(@as(u32, 4), projected.column);
    try std.testing.expectEqualStrings("secret reaches response", projected.summary);
    try std.testing.expectEqual(@as(usize, 0), projected.constraints.len);
    try std.testing.expectEqual(@as(usize, 0), projected.io_calls.len);
}

test "stable severities preserve wire order and labels" {
    const expected = [_][]const u8{ "error", "warning", "advisory" };
    inline for (@typeInfo(Severity).@"enum".field_names, expected) |field, label| {
        const severity: Severity = @fromBackingInt(@intCast(@backingInt(@field(Severity, field))));
        try std.testing.expectEqualStrings(label, severity.label());
    }
}

test "project preserves verifier result_shape" {
    const FakeIrView = struct {
        fn getLoc(_: @This(), node: u32) ?SourceLocation {
            if (node != 3) return null;
            return .{ .line = 2, .column = 5, .offset = 10, .end_offset = 14 };
        }
    };
    const diagnostic: handler_verifier.Diagnostic = .{
        .severity = .err,
        .kind = .unchecked_result_value,
        .node = 3,
        .message = "unchecked result",
        .help = "check result.ok",
        .result_shape = .unchecked_value,
    };

    const projected = project(.verifier, diagnostic, FakeIrView{}).?;
    try std.testing.expectEqualStrings("ZTS303", projected.code);
    try std.testing.expectEqual(@as(?result_use.ResultShape, .unchecked_value), projected.result_shape);
    try std.testing.expectEqual(@as(?[]const u8, null), projected.result_subject);
}
