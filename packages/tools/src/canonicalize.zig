//! Compiler-authored canonical refactor previews.
//!
//! Emits local rewrite intents only. Callers still apply any replacement
//! through edit-simulate / compiler veto; this module never writes source.

const std = @import("std");
const writeAllFd = @import("zts").file_io.writeAllFd;
const zts = @import("zts");
const project_config_mod = @import("project_config");
const precompile = @import("precompile.zig");
const precompile_imports = @import("precompile_imports.zig");
const edit_simulate = @import("edit_simulate.zig");
const writeJsonString = zts.writeJsonString;
const repairPolicy = zts.RepairPolicy;
pub const RepairIntent = zts.RepairIntent;

/// One rewrite, span-keyed (D3 §5).
///
/// This is the single repair vocabulary. One span-keyed representation means
/// one apply path and one set of guards for every rule.
///
/// A whole-line rewrite is a span rewrite over the line's bytes, so the
/// line-keyed producers lost nothing by moving: `appendRepairUnique` computes
/// the span from the line it was already replacing whole. What the move buys is
/// that a replacement may now contain newlines, and that two rewrites on one
/// line are refused for the reason that is actually true - their spans overlap -
/// rather than because the applier walked lines.
pub const Repair = struct {
    /// The typed intent this rewrite realizes. The span-keyed side has carried
    /// one since it existed; the line-keyed side carried a free string, which is
    /// what made three vocabularies out of one. They are one enum now.
    intent: RepairIntent,
    /// Exact diagnostic that authorized this instance. Empty only in tests
    /// that exercise generic span mechanics; a gradable application requires
    /// the compiler-produced code.
    diagnostic_code: []const u8 = "",
    /// The spec 4.2.1 idiom row this repair realizes, or null when it repairs a
    /// restriction instead. Most repairs are the latter.
    idiom_id: ?[]const u8 = null,
    /// Half-open byte span `[start_offset, end_offset)` into the source this
    /// repair was computed against. A span producer sets both; a line producer
    /// leaves them at zero and `appendRepairUnique` derives them from the line,
    /// which is why they carry a default rather than being required.
    start_offset: usize = 0,
    end_offset: usize = 0,
    /// 1-based position of `start_offset`, kept for reporting and for the v1
    /// `canonicalize --json` shape, which names a line. A line producer sets
    /// them; a span producer leaves them and the appender derives them from the
    /// offset, so neither side has to carry the other's coordinate system.
    line: u32 = 0,
    column: u32 = 0,
    /// Human-readable reason, duped into the repair's allocator. The empty
    /// string is the not-owned sentinel: a span producer has the diagnostic's
    /// own message beside it and does not copy one.
    message: []const u8 = "",
    replacement: []const u8,
    /// Snapshot of `source[start_offset..end_offset]` when the repair was
    /// built, re-validated before splicing. Required, not optional: an absent
    /// snapshot makes the staleness check skip silently, which is the one thing
    /// the field exists to prevent.
    original: []const u8,

    pub fn deinit(self: *Repair, allocator: std.mem.Allocator) void {
        freeRepairOwned(allocator, self);
    }
};

/// The repairs one analysis pass produced for one file. Both builders fill
/// this: the line-derived rules and the span-derived ones share a list because
/// they share a vocabulary. What is still separate is the normalize loop's
/// policy of driving one group per pass, which is what keeps a critical pair
/// observable to the confluence harness.
pub const Result = struct {
    file: []const u8,
    repairs: std.ArrayListUnmanaged(Repair) = .empty,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        for (self.repairs.items) |*r| freeRepairOwned(allocator, r);
        self.repairs.deinit(allocator);
        self.* = .{ .file = "" };
    }
};

pub const SimulationSummary = struct {
    ok: bool,
    total: u32,
    new_count: u32,
    preexisting_count: u32,
};

pub const CollectOptions = struct {
    sql_schema_path: ?[]const u8 = null,
    policy_source: ?[]const u8 = null,
};

pub fn collect(allocator: std.mem.Allocator, file: []const u8) !Result {
    const source = try zts.file_io.readFile(allocator, file, 10 * 1024 * 1024);
    defer allocator.free(source);
    var ctx = try project_config_mod.discoverAnalysisContext(allocator, file, null);
    defer ctx.deinit(allocator);
    const policy_source = try ctx.readPolicySource(allocator);
    defer if (policy_source) |src| allocator.free(src);
    return collectFromSourceWithOptions(allocator, source, file, .{
        .sql_schema_path = ctx.sqlite,
        .policy_source = policy_source,
    });
}

/// Like `collect`, but analyzes pre-read `source` against `virtual_path`
/// instead of reading the file from disk. This is the entry point the
/// fixed-point `normalize` loop drives: each pass rewrites source in memory
/// and re-collects without touching the filesystem.
pub fn collectFromSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
) !Result {
    return collectFromSourceWithOptions(allocator, source, virtual_path, .{});
}

pub fn collectFromSourceWithOptions(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    options: CollectOptions,
) !Result {
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, source, virtual_path, .{
        .sql_schema_path = options.sql_schema_path,
        .policy_source = options.policy_source,
        .json_mode = true,
    });
    defer check.deinit(allocator);

    if (check.analyzer_error) |err| return err;

    var result = Result{ .file = virtual_path };
    errdefer result.deinit(allocator);

    try buildLineRepairs(allocator, source, check.json_diagnostics.items, &result);
    return result;
}

/// Translate the diagnostics from one analysis pass into concrete refactors.
/// Shared by `collectFromSource` and the fixed-point `normalizeSource` loop so
/// both read refactors from the same diagnostic set.
fn buildLineRepairs(
    allocator: std.mem.Allocator,
    source: []const u8,
    diagnostics: []const precompile.json_diag.JsonDiagnostic,
    result: *Result,
) !void {
    for (diagnostics) |diag| {
        const line = sourceLine(source, diag.line) orelse continue;
        if (std.mem.eql(u8, diag.code, "ZTS072")) {
            const replacement = canonicalFunctionReplacement(allocator, line) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendRepairUnique(allocator, source, result, .{
                .intent = if (std.mem.startsWith(u8, std.mem.trim(u8, line, " \t"), "export "))
                    .replace_export_arrow_with_function
                else
                    .replace_arrow_with_function,
                .diagnostic_code = diag.code,
                .line = diag.line,
                .column = diag.column,
                .message = try allocator.dupe(u8, diag.message),
                .replacement = replacement,
                .original = try allocator.dupe(u8, line),
            });
        } else if (std.mem.eql(u8, diag.code, "ZTS604")) {
            const replacement = avoidableLetReplacement(allocator, line) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendRepairUnique(allocator, source, result, .{
                .intent = if (std.mem.find(u8, line, "for (let ") != null)
                    .canonicalize_for_of_const
                else
                    .replace_let_with_const,
                .diagnostic_code = diag.code,
                .line = diag.line,
                .column = diag.column,
                .message = try allocator.dupe(u8, diag.message),
                .replacement = replacement,
                .original = try allocator.dupe(u8, line),
            });
        } else if (std.mem.eql(u8, diag.code, "ZTS613")) {
            const replacement = compoundAssignReplacement(allocator, line) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendRepairUnique(allocator, source, result, .{
                .intent = .replace_compound_assign_with_explicit,
                .diagnostic_code = diag.code,
                .line = diag.line,
                .column = diag.column,
                .message = try allocator.dupe(u8, diag.message),
                .replacement = replacement,
                .original = try allocator.dupe(u8, line),
            });
        } else if (std.mem.eql(u8, diag.code, "ZTS620")) {
            const positive = redundantBoolComparePositive(diag.suggestion) orelse continue;
            const replacement = redundantBoolCompareReplacement(allocator, line, diag.column, positive) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendRepairUnique(allocator, source, result, .{
                .intent = .drop_redundant_bool_compare,
                .diagnostic_code = diag.code,
                .line = diag.line,
                .column = diag.column,
                .message = try allocator.dupe(u8, diag.message),
                .replacement = replacement,
                .original = try allocator.dupe(u8, line),
            });
        } else if (std.mem.eql(u8, diag.code, "ZTS602")) {
            const replacement = capabilityAliasReplacement(allocator, source, diag, diagnostics) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendRepairUnique(allocator, source, result, replacement);
        }
    }
}

/// Append a line-keyed repair, filling its span from the line it names.
///
/// Producers do not set offsets. They already knew which line they were
/// replacing whole and had already duped its text as the snapshot, so the span
/// is derived here from those two facts and checked against the source before
/// the repair is stored: a snapshot that does not match the bytes it claims is
/// refused rather than carried to the applier, where it would fail later and
/// further from the producer that got it wrong.
fn appendRepairUnique(
    allocator: std.mem.Allocator,
    source: []const u8,
    result: *Result,
    repair: Repair,
) !void {
    var owned = repair;
    const span = lineSpan(source, owned.line) orelse {
        freeRepairOwned(allocator, &owned);
        return;
    };
    if (!std.mem.eql(u8, source[span.start..span.end], owned.original)) {
        freeRepairOwned(allocator, &owned);
        return error.StaleRepair;
    }
    owned.start_offset = span.start;
    owned.end_offset = span.end;

    for (result.repairs.items) |*existing| {
        if (existing.start_offset == owned.start_offset and
            existing.end_offset == owned.end_offset and
            std.mem.eql(u8, existing.replacement, owned.replacement))
        {
            if (owned.intent == .canonicalize_capability_key_alias) {
                existing.intent = owned.intent;
                existing.column = owned.column;
                // Move ownership of the duped message: free the old one, take
                // owned's, and clear owned's so freeRepairOwned skips it.
                if (existing.message.len > 0) allocator.free(existing.message);
                existing.message = owned.message;
                owned.message = "";
            }
            freeRepairOwned(allocator, &owned);
            return;
        }
    }
    result.repairs.append(allocator, owned) catch |err| {
        freeRepairOwned(allocator, &owned);
        return err;
    };
}

fn freeRepairOwned(allocator: std.mem.Allocator, repair: *Repair) void {
    // `message` is duped into `allocator` at every build site (ENG-3: it must
    // outlive the CheckResult whose diagnostics it was copied from). The empty
    // string is the freed/moved-out sentinel and is never heap-owned.
    if (repair.message.len > 0) allocator.free(repair.message);
    allocator.free(repair.replacement);
    allocator.free(repair.original);
    repair.* = .{
        .intent = .canonicalize_capability_key_alias,
        .start_offset = 0,
        .end_offset = 0,
        .line = 0,
        .column = 0,
        .message = "",
        .replacement = "",
        .original = "",
    };
}

/// Find the index of the `=>` that is NOT nested inside parens/brackets/angles.
/// Returns the index of `=` in the first outermost `=>`, or null if none found.
fn findOutermostArrow(s: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '(', '[', '<' => depth += 1,
            ')', ']', '>' => if (depth > 0) {
                depth -= 1;
            },
            '=' => if (depth == 0 and i + 1 < s.len and s[i + 1] == '>') return i,
            else => {},
        }
    }
    return null;
}

pub fn canonicalFunctionReplacement(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const is_export = std.mem.startsWith(u8, trimmed, "export const ");
    const prefix_len: usize = if (is_export) "export const ".len else "const ".len;
    if (!is_export and !std.mem.startsWith(u8, trimmed, "const ")) return error.UnsupportedRefactor;

    const rest = trimmed[prefix_len..];
    const eq = assignmentEquals(rest) orelse return error.UnsupportedRefactor;
    const raw_name = std.mem.trim(u8, rest[0..eq], " \t");
    if (raw_name.len == 0) return error.UnsupportedRefactor;
    for (raw_name) |c| {
        if (c == ':' or std.ascii.isWhitespace(c)) return error.UnsupportedRefactor;
    }

    const arrow_source = std.mem.trim(u8, rest[eq + 1 ..], " \t");
    // Find the outermost `=>` — skip any `=>` that appears inside nested
    // parentheses, brackets, or angle brackets (e.g. parameter type annotations
    // like `(fn: (x: number) => string) => body`).
    const arrow = findOutermostArrow(arrow_source) orelse return error.UnsupportedRefactor;
    const signature = std.mem.trim(u8, arrow_source[0..arrow], " \t");
    if (std.mem.startsWith(u8, signature, "<")) return error.UnsupportedRefactor;
    const needs_param_parens = !std.mem.startsWith(u8, signature, "(");
    const function_signature = if (needs_param_parens)
        try allocator.print("({s})", .{signature})
    else
        signature;
    defer if (needs_param_parens) allocator.free(function_signature);
    var body = std.mem.trim(u8, arrow_source[arrow + 2 ..], " \t");
    if (std.mem.endsWith(u8, body, ";")) body = std.mem.trim(u8, body[0 .. body.len - 1], " \t");

    const export_prefix: []const u8 = if (is_export) "export " else "";
    if (std.mem.startsWith(u8, body, "{")) {
        return allocator.print("{s}function {s}{s} {s}", .{
            export_prefix,
            raw_name,
            function_signature,
            body,
        });
    }

    return allocator.print("{s}function {s}{s} {{ return {s}; }}", .{
        export_prefix,
        raw_name,
        function_signature,
        body,
    });
}

pub fn avoidableLetReplacement(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    const trimmed_left = std.mem.trimStart(u8, line, " \t");
    const indent_len = line.len - trimmed_left.len;
    const indent = line[0..indent_len];
    if (std.mem.startsWith(u8, trimmed_left, "let ")) {
        return allocator.print("{s}const {s}", .{
            indent,
            trimmed_left["let ".len..],
        });
    }

    const needle = "for (let ";
    const at = std.mem.find(u8, line, needle) orelse return error.UnsupportedRefactor;
    return allocator.print("{s}for (const {s}", .{
        line[0..at],
        line[at + needle.len ..],
    });
}

/// ZTS613: rewrite a compound assignment `lhs OP= rhs` into the explicit
/// `lhs = lhs OP rhs` so the read and the write are both visible.
///
/// Conservative by design: only the arithmetic operators (`+= -= *= /= %=`)
/// are handled, and the target must be a *simple lvalue* — an identifier or a
/// dotted-identifier chain (`a`, `a.b.c`). A target containing a call or index
/// (`f().x`, `a[i]`) is refused with `UnsupportedRefactor`, because expanding
/// it would re-evaluate a possibly side-effecting base expression twice and
/// change behavior. Bitwise/shift compound operators are likewise refused to
/// avoid the `<=`/`<<=` and `>=`/`>>=` lexing ambiguity; the agent falls back
/// to a manual edit there.
pub fn compoundAssignReplacement(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    const trimmed_left = std.mem.trimStart(u8, line, " \t");
    const indent = line[0 .. line.len - trimmed_left.len];

    // Find the compound-assignment `=`: the first `=` immediately preceded by
    // an arithmetic operator and not itself part of `==`.
    var i: usize = indent.len;
    while (i < line.len) : (i += 1) {
        if (line[i] != '=') continue;
        if (i == indent.len) continue;
        if (i + 1 < line.len and line[i + 1] == '=') continue; // ==, ===
        const op_char = line[i - 1];
        if (!isArithmeticOpChar(op_char)) continue;

        const lhs = std.mem.trim(u8, line[indent.len .. i - 1], " \t");
        const rhs = std.mem.trimStart(u8, line[i + 1 ..], " \t");
        if (!isSimpleLvalue(lhs)) return error.UnsupportedRefactor;
        if (rhs.len == 0) return error.UnsupportedRefactor;

        // Separate the expression from a trailing ';' so we parenthesize only
        // the expression. Refuse anything with an interior ';' or a comment -
        // those defeat the simple textual split and must be edited by hand.
        const rhs_trimmed = std.mem.trimEnd(u8, rhs, " \t");
        const has_semi = rhs_trimmed.len > 0 and rhs_trimmed[rhs_trimmed.len - 1] == ';';
        const expr = if (has_semi) std.mem.trimEnd(u8, rhs_trimmed[0 .. rhs_trimmed.len - 1], " \t") else rhs_trimmed;
        const trailer: []const u8 = if (has_semi) ";" else "";
        if (expr.len == 0) return error.UnsupportedRefactor;
        if (std.mem.findScalar(u8, expr, ';') != null) return error.UnsupportedRefactor;
        if (std.mem.find(u8, expr, "//") != null or std.mem.find(u8, expr, "/*") != null) {
            return error.UnsupportedRefactor;
        }

        // A single atom (identifier, number, dotted chain) needs no parens, so
        // `n += 1` stays `n = n + 1`. Any compound expression MUST be
        // parenthesized: `total -= fee + tax` becomes `total = total - (fee +
        // tax)`, not `total = total - fee + tax` which reassociates to
        // `(total - fee) + tax` and silently changes the result.
        if (isAtomicRhs(expr)) {
            return allocator.print("{s}{s} = {s} {c} {s}{s}", .{
                indent, lhs, lhs, op_char, expr, trailer,
            });
        }
        if (!delimitersBalanced(expr)) return error.UnsupportedRefactor;
        return allocator.print("{s}{s} = {s} {c} ({s}){s}", .{
            indent, lhs, lhs, op_char, expr, trailer,
        });
    }
    return error.UnsupportedRefactor;
}

fn isArithmeticOpChar(c: u8) bool {
    return c == '+' or c == '-' or c == '*' or c == '/' or c == '%';
}

/// True when `expr` is a single atom needing no parentheses on the right of a
/// rewritten compound assignment: an identifier, number, or dotted chain. Any
/// expression containing a top-level operator, call, index, or string literal
/// returns false and is parenthesized to preserve operator precedence.
fn isAtomicRhs(expr: []const u8) bool {
    if (expr.len == 0) return false;
    for (expr) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '$')) return false;
    }
    return true;
}

/// ZTS620: rewrite `x === true` / `x !== false` -> `x` and `x === false`
/// / `x !== true` -> `!x` (and the operand-reversed forms), in place on the
/// line that carries the comparison. The strict checker only fires for a
/// statically-boolean value operand, so dropping the literal comparison is
/// behavior-preserving: for a boolean `x`, `x === true` is exactly `x`.
///
/// `column` is the 1-based column at which the comparison *operator*
/// (`===`/`!==`) starts on `line` -- the location `IrView.getLoc` reports for
/// a binary-expression node. `positive` selects the `x` form (`=== true` /
/// `!== false`) over the negated `!x` form; the caller reads it from the
/// diagnostic help text.
///
/// Conservative by design: the *value* operand must be a simple lvalue (an
/// identifier or dotted-identifier chain such as `a` or `a.b.c`). A value
/// operand containing a call, index, or operator is refused with
/// `UnsupportedRefactor` so the comparison stays a flagged hard error rather
/// than risk a mis-parsed span or an unparenthesised `!`-precedence change.
pub fn redundantBoolCompareReplacement(
    allocator: std.mem.Allocator,
    line: []const u8,
    column: u32,
    positive: bool,
) ![]u8 {
    if (column == 0) return error.UnsupportedRefactor;
    const op_start: usize = @as(usize, column) - 1;
    if (op_start + 3 > line.len) return error.UnsupportedRefactor;

    // Operator: strict equality or strict inequality at the diagnostic column.
    const op = line[op_start .. op_start + 3];
    if (!std.mem.eql(u8, op, "===") and !std.mem.eql(u8, op, "!==")) return error.UnsupportedRefactor;

    // Left operand: scan backwards over whitespace, then over an operand token.
    const left_ws_end = trimSpacesBack(line, op_start);
    const left_start = scanOperandTokenBack(line, left_ws_end) orelse return error.UnsupportedRefactor;
    const left_tok = line[left_start..left_ws_end];

    // Right operand: scan forwards over whitespace, then over an operand token.
    const right_start = skipSpaces(line, op_start + 3);
    const right_tok = scanOperandToken(line, right_start) orelse return error.UnsupportedRefactor;
    const right_end = right_start + right_tok.len;

    const left_is_literal = isBoolLiteralToken(left_tok);
    const right_is_literal = isBoolLiteralToken(right_tok);
    // Exactly one side is the boolean literal (the strict checker's invariant).
    if (left_is_literal == right_is_literal) return error.UnsupportedRefactor;

    const value = if (left_is_literal) right_tok else left_tok;
    if (!isSimpleLvalue(value)) return error.UnsupportedRefactor;

    // The comparison span on the line is [left_start, right_end). Replace it
    // with the bare boolean (`x`) or its negation (`!x`), preserving everything
    // around it.
    const replacement_core = if (positive)
        try allocator.dupe(u8, value)
    else
        try allocator.print("!{s}", .{value});
    defer allocator.free(replacement_core);

    return allocator.print("{s}{s}{s}", .{
        line[0..left_start],
        replacement_core,
        line[right_end..],
    });
}

/// Scan a single operand token starting at `pos`: either a boolean literal
/// (`true`/`false`) or a simple-lvalue chain (`a`, `a.b.c`). Returns the token
/// slice, or null when `pos` does not begin one. Used to bound the operand
/// spans of a ZTS620 comparison without a full expression parser.
fn scanOperandToken(line: []const u8, pos: usize) ?[]const u8 {
    if (pos >= line.len or !isIdentStart(line[pos])) return null;
    var end = pos + 1;
    while (end < line.len) {
        const c = line[end];
        if (isIdentContinue(c)) {
            end += 1;
            continue;
        }
        if (c == '.' and end + 1 < line.len and isIdentStart(line[end + 1])) {
            end += 1;
            continue;
        }
        break;
    }
    return line[pos..end];
}

/// Find the start index of the operand token whose last character is at
/// `end - 1` (exclusive `end`), walking back over ident-continue characters and
/// dotted-chain separators. Returns null when `[?..end)` is not a valid simple
/// operand (e.g. it is preceded by a `)` or `]`, signalling a call/index whose
/// span this line-local scan cannot bound safely).
fn scanOperandTokenBack(line: []const u8, end: usize) ?usize {
    if (end == 0) return null;
    var start = end;
    while (start > 0) {
        const c = line[start - 1];
        if (isIdentContinue(c)) {
            start -= 1;
            continue;
        }
        // A dot continues a member chain only when an identifier sits on both
        // sides of it (`a.b`), never a leading dot or `).foo`.
        if (c == '.' and start >= 2 and (isIdentContinue(line[start - 2]))) {
            start -= 1;
            continue;
        }
        break;
    }
    if (start == end) return null;
    if (!isIdentStart(line[start])) return null;
    // Refuse a token that is the tail of a larger member/call/index expression
    // the line-local scan cannot bound (`obj().foo`, `a[i].foo`): the `.` before
    // `start` was not consumed because its left side was `)`/`]`. Rewriting only
    // the tail would splice `!foo` after `obj().`, producing `obj().!foo`.
    if (start > 0) {
        const before = line[start - 1];
        if (before == '.' or before == ')' or before == ']') return null;
    }
    return start;
}

/// Trim trailing spaces/tabs from `[0..end)`, returning the new exclusive end.
fn trimSpacesBack(line: []const u8, end: usize) usize {
    var e = end;
    while (e > 0 and (line[e - 1] == ' ' or line[e - 1] == '\t')) e -= 1;
    return e;
}

fn isBoolLiteralToken(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false");
}

fn skipSpaces(line: []const u8, pos: usize) usize {
    var i = pos;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

/// Read the positive/negated form of a ZTS620 rewrite from the diagnostic help
/// text. The strict checker emits `... use the boolean directly: \`x\`` for the
/// `x` form and `... negate the boolean directly: \`!x\`` for the `!x` form.
fn redundantBoolComparePositive(help: ?[]const u8) ?bool {
    const text = help orelse return null;
    if (std.mem.find(u8, text, "use the boolean directly") != null) return true;
    if (std.mem.find(u8, text, "negate the boolean directly") != null) return false;
    return null;
}

/// A simple lvalue is an identifier or dotted-identifier chain: re-evaluating
/// it is side-effect-free, so `lhs = lhs OP rhs` preserves behavior.
fn isSimpleLvalue(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!isIdentStart(s[0])) return false;
    var prev_dot = false;
    for (s, 0..) |c, idx| {
        if (c == '.') {
            // No leading/trailing/double dots.
            if (idx == 0 or idx == s.len - 1 or prev_dot) return false;
            prev_dot = true;
            continue;
        }
        if (!isIdentContinue(c)) return false;
        prev_dot = false;
    }
    return true;
}

const AliasReplacement = struct {
    line: u32,
    replacement: []const u8,
    original_line: []const u8,
};

fn capabilityAliasReplacement(
    allocator: std.mem.Allocator,
    source: []const u8,
    diag: precompile.json_diag.JsonDiagnostic,
    diagnostics: []const precompile.json_diag.JsonDiagnostic,
) !Repair {
    const call_line = sourceLine(source, diag.line) orelse return error.UnsupportedRefactor;
    const ident = identifierAtColumn(call_line, diag.column) orelse return error.UnsupportedRefactor;
    const alias = findLiteralLetAlias(allocator, source, ident, diag.line, diagnostics) catch |err| switch (err) {
        error.UnsupportedRefactor => return error.UnsupportedRefactor,
        else => return err,
    };
    // alias.replacement / alias.original_line are heap-owned; free them if the
    // message dupe below OOMs (they are never appended to result.repairs on
    // that path, so no later cleanup reclaims them).
    errdefer allocator.free(alias.replacement);
    errdefer allocator.free(alias.original_line);
    return .{
        .intent = .canonicalize_capability_key_alias,
        .diagnostic_code = diag.code,
        .line = alias.line,
        .column = 1,
        .message = try allocator.dupe(u8, "make capability key alias compiler-visible"),
        .replacement = alias.replacement,
        .original = alias.original_line,
    };
}

fn identifierAtColumn(line: []const u8, column: u32) ?[]const u8 {
    if (column == 0) return null;
    var start: usize = @as(usize, column) - 1;
    if (start >= line.len) return null;
    while (start < line.len and std.ascii.isWhitespace(line[start])) start += 1;
    if (start >= line.len or !isIdentStart(line[start])) return null;
    var end = start + 1;
    while (end < line.len and isIdentContinue(line[end])) end += 1;
    return line[start..end];
}

fn findLiteralLetAlias(
    allocator: std.mem.Allocator,
    source: []const u8,
    ident: []const u8,
    use_line: u32,
    diagnostics: []const precompile.json_diag.JsonDiagnostic,
) !AliasReplacement {
    const block_start = enclosingBlockStartLine(source, use_line) orelse return error.UnsupportedRefactor;
    var line_num: u32 = 1;
    var start: usize = 0;
    for (source, 0..) |c, i| {
        if (c == '\n') {
            if (line_num >= block_start and line_num < use_line) {
                if (try literalLetAliasReplacement(allocator, source[start..i], ident, line_num, diagnostics)) |replacement| return replacement;
            }
            line_num += 1;
            start = i + 1;
        }
    }
    return error.UnsupportedRefactor;
}

fn literalLetAliasReplacement(
    allocator: std.mem.Allocator,
    line: []const u8,
    ident: []const u8,
    line_num: u32,
    diagnostics: []const precompile.json_diag.JsonDiagnostic,
) !?AliasReplacement {
    if (!hasDiagnosticAt(diagnostics, "ZTS604", line_num)) return null;
    const trimmed_left = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed_left, "let ")) return null;
    const rest = trimmed_left["let ".len..];
    if (!std.mem.startsWith(u8, rest, ident)) return null;
    const after_name = rest[ident.len..];
    if (after_name.len > 0 and isIdentContinue(after_name[0])) return null;
    const eq = assignmentEquals(after_name) orelse return null;
    const rhs = std.mem.trimStart(u8, after_name[eq + 1 ..], " \t");
    if (!isStaticLiteralExpression(rhs)) return null;
    return .{
        .line = line_num,
        .replacement = try avoidableLetReplacement(allocator, line),
        .original_line = try allocator.dupe(u8, line),
    };
}

fn enclosingBlockStartLine(source: []const u8, use_line: u32) ?u32 {
    var open_lines: [128]u32 = undefined;
    var depth: usize = 0;
    var line_num: u32 = 1;
    var i: usize = 0;
    while (i < source.len and line_num < use_line) {
        const c = source[i];
        if (c == '\n') {
            line_num += 1;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            i += 2;
            while (i < source.len and source[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
            i += 2;
            while (i < source.len and line_num < use_line) {
                if (source[i] == '\n') {
                    line_num += 1;
                    i += 1;
                    continue;
                }
                if (source[i] == '*' and i + 1 < source.len and source[i + 1] == '/') {
                    i += 2;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') {
            const quote = c;
            i += 1;
            while (i < source.len and line_num < use_line) {
                if (source[i] == '\\' and i + 1 < source.len) {
                    if (source[i + 1] == '\n') line_num += 1;
                    i += 2;
                    continue;
                }
                if (source[i] == '\n') {
                    line_num += 1;
                    i += 1;
                    if (quote != '`') break;
                    continue;
                }
                if (source[i] == quote) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if (c == '{') {
            if (depth < open_lines.len) open_lines[depth] = line_num + 1;
            depth += 1;
        } else if (c == '}') {
            if (depth > 0) depth -= 1;
        }
        i += 1;
    }
    if (depth == 0) return null;
    return open_lines[@min(depth, open_lines.len) - 1];
}

fn hasDiagnosticAt(diagnostics: []const precompile.json_diag.JsonDiagnostic, code: []const u8, line: u32) bool {
    for (diagnostics) |diag| {
        if (diag.line == line and std.mem.eql(u8, diag.code, code)) return true;
    }
    return false;
}

fn isStaticLiteralExpression(source: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, source, " \t\r;");
    if (trimmed.len == 0) return false;
    if (trimmed[0] == '"' or trimmed[0] == '\'') return quotedLiteralConsumes(trimmed, trimmed[0]) == trimmed.len;
    if (trimmed[0] == '`') return quotedLiteralConsumes(trimmed, '`') == trimmed.len and std.mem.find(u8, trimmed, "${") == null;
    for (trimmed) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn quotedLiteralConsumes(source: []const u8, quote: u8) usize {
    if (source.len == 0 or source[0] != quote) return 0;
    var escaped = false;
    var i: usize = 1;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == quote) return i + 1;
    }
    return 0;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isIdentContinue(c: u8) bool {
    return isIdentStart(c) or std.ascii.isDigit(c);
}

fn assignmentEquals(source: []const u8) ?usize {
    for (source, 0..) |c, i| {
        if (c != '=') continue;
        if (i + 1 < source.len and source[i + 1] == '>') continue;
        return i;
    }
    return null;
}

pub fn sourceLine(source: []const u8, line_num: u32) ?[]const u8 {
    const span = lineSpan(source, line_num) orelse return null;
    return source[span.start..span.end];
}

pub const Span = struct { start: usize, end: usize };

/// The half-open byte span of line `line_num`, excluding its newline. Every
/// line-keyed producer replaces its line entire, so this is the span of the
/// repair it emits, and deriving it in one place is what let the producers
/// move to the span vocabulary without each learning to count bytes.
pub fn lineSpan(source: []const u8, line_num: u32) ?Span {
    if (line_num == 0) return null;
    var current: u32 = 1;
    var start: usize = 0;
    for (source, 0..) |c, i| {
        if (c == '\n') {
            if (current == line_num) return .{ .start = start, .end = i };
            current += 1;
            start = i + 1;
        }
    }
    if (current == line_num) return .{ .start = start, .end = source.len };
    return null;
}

// ---------------------------------------------------------------------------
// Applying repairs
// ---------------------------------------------------------------------------
//
// One path. A whole-line rewrite is a span rewrite over the line's bytes.

/// Convert a 1-based (line, column) byte position into a byte offset into
/// `source`. Returns null when the position is out of range. Column is a byte
/// column (the tokenizer computes it as `pos - line_start + 1`), and the
/// The TypeScript parser reports positions in the original source, so a
/// diagnostic column maps to the same byte offset the rewriter scans.
fn lineColToOffset(source: []const u8, line: u32, column: u32) ?usize {
    if (line == 0 or column == 0) return null;
    var current: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (current < line and i < source.len) : (i += 1) {
        if (source[i] == '\n') {
            current += 1;
            line_start = i + 1;
        }
    }
    if (current != line) return null;
    const offset = line_start + (@as(usize, column) - 1);
    if (offset > source.len) return null;
    return offset;
}

/// Apply a set of repairs to `source`, returning fresh owned output. This is
/// the only application path.
///
/// The set must be NON-OVERLAPPING: any two spans that overlap are a caller bug
/// (the normalize loop only ever passes the innermost non-overlapping subset
/// per pass), and are rejected with `error.OverlappingRepairs`. Two whole-line
/// repairs on one line have identical spans and are refused by that same rule;
/// two repairs on one line whose spans do not overlap both apply.
///
/// Each repair's `original` snapshot must still match `source[start..end)`,
/// else `error.StaleRepair`. A span outside the source is
/// `error.RepairOutOfBounds`. Spans are spliced in ascending order so an
/// earlier splice never shifts a later span's offsets.
pub fn applyRepairs(
    allocator: std.mem.Allocator,
    source: []const u8,
    rewrites: []const Repair,
) ![]u8 {
    if (rewrites.len == 0) return allocator.dupe(u8, source);

    // Order indices by ascending start offset so we can both detect overlaps
    // and splice deterministically. A bounded insertion sort over a small set.
    const order = try allocator.alloc(usize, rewrites.len);
    defer allocator.free(order);
    for (order, 0..) |*o, i| o.* = i;
    for (1..order.len) |i| {
        var j = i;
        while (j > 0 and rewrites[order[j - 1]].start_offset > rewrites[order[j]].start_offset) : (j -= 1) {
            const tmp = order[j - 1];
            order[j - 1] = order[j];
            order[j] = tmp;
        }
    }

    // Validate bounds, overlap, and the original snapshot for each span.
    var prev_end: ?usize = null;
    var prev_start: ?usize = null;
    for (order) |idx| {
        const rw = rewrites[idx];
        if (rw.start_offset > rw.end_offset or rw.end_offset > source.len) return error.RepairOutOfBounds;
        if (prev_end) |pe| {
            if (rw.start_offset < pe) return error.OverlappingRepairs;
        }
        // Two empty spans at one offset do not trip the `<` test above, and two
        // repairs that both replace nothing at the same point are still two
        // answers to one question.
        if (prev_start) |ps| {
            if (rw.start_offset == ps and rw.end_offset == prev_end.?) return error.OverlappingRepairs;
        }
        if (!std.mem.eql(u8, source[rw.start_offset..rw.end_offset], rw.original)) return error.StaleRepair;
        prev_start = rw.start_offset;
        prev_end = rw.end_offset;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cursor: usize = 0;
    for (order) |idx| {
        const rw = rewrites[idx];
        try out.appendSlice(allocator, source[cursor..rw.start_offset]);
        try out.appendSlice(allocator, rw.replacement);
        cursor = rw.end_offset;
    }
    try out.appendSlice(allocator, source[cursor..]);
    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Span-repair construction (from diagnostics)
// ---------------------------------------------------------------------------

/// Apply the one span-keyed rewrite that the requested intent asks for at
/// `line`, returning fresh owned source.
///
/// The normalize loop drives `buildRepairs` over a whole file and
/// applies every non-overlapping rewrite per pass. A repair client asks a
/// narrower question - "realize this one intent, at this one line" - and until
/// this entry point existed it had no way to ask it: the five span-keyed
/// intents were reachable only by normalizing the entire file, which changes
/// far more than the diagnostic the client is answering.
///
/// Refuses rather than guesses in three cases. No matching rewrite means the
/// construct is not one a provably-safe rewrite can be formed for, and it stays
/// a flagged hard error. More than one match on the line means the intent does
/// not name a unique construct - `Intent` carries no column, so there is
/// nothing to disambiguate with. A rewrite that spans other rewrites is left
/// alone, because splicing an outer construct while an inner one is still
/// present is the ordering the normalize loop resolves over several passes and
/// a single-intent apply has only one.
pub fn applyStatementIntent(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    intent: RepairIntent,
    line: u32,
) ![]u8 {
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, source, virtual_path, .{
        .json_mode = true,
    });
    defer check.deinit(allocator);

    if (check.analyzer_error) |err| return err;

    var stmt_result = Result{ .file = "" };
    defer stmt_result.deinit(allocator);
    try buildSpanRepairs(allocator, source, check.json_diagnostics.items, &stmt_result);

    var chosen: ?Repair = null;
    for (stmt_result.repairs.items) |rw| {
        if (rw.intent != intent) continue;
        if (rw.line != line) continue;
        if (chosen != null) return error.UnsupportedRepairIntent;
        chosen = rw;
    }
    const only = chosen orelse return error.UnsupportedRepairIntent;

    for (stmt_result.repairs.items) |other| {
        if (other.start_offset == only.start_offset and other.end_offset == only.end_offset) continue;
        const contains = only.start_offset <= other.start_offset and other.end_offset <= only.end_offset;
        if (contains) return error.UnsupportedRepairIntent;
    }

    var one = [_]Repair{only};
    const candidate = try applyRepairs(allocator, source, &one);
    errdefer allocator.free(candidate);
    const validated = try selectValidated(allocator, source, &one, virtual_path, null, null, null);
    defer allocator.free(validated);
    if (validated.len != 1) return error.UnsupportedRepairIntent;
    return candidate;
}

/// The 1-based line `offset` falls on.
pub fn offsetLine(source: []const u8, offset: usize) u32 {
    var line: u32 = 1;
    var i: usize = 0;
    while (i < offset and i < source.len) : (i += 1) {
        if (source[i] == '\n') line += 1;
    }
    return line;
}

/// Translate the diagnostics from one analysis pass into span-keyed
/// rewrites. The sibling of `buildRefactors` for the multi-line / convention
/// rules: each landed rule dispatches on `diag.code` to a builder that derives
/// the construct's byte span from the source and the diagnostic's start
/// position, returning `error.UnsupportedRefactor` to leave the construct a
/// flagged hard error when a provably-safe rewrite cannot be formed.
fn buildSpanRepairs(
    allocator: std.mem.Allocator,
    source: []const u8,
    diagnostics: []const precompile.json_diag.JsonDiagnostic,
    result: *Result,
) !void {
    for (diagnostics) |diag| {
        // The producer owns the diagnostic-specific intent. An effectful
        // ternary can be described, but its M3 row remains planned and every
        // apply path refuses it. A pure chained ternary is eligible for the
        // independent kernel discharge below.
        if (std.mem.eql(u8, diag.code, "ZTS612") or std.mem.eql(u8, diag.code, "ZTS621")) {
            const intent = diag.repair_intent orelse continue;
            if (intent != .replace_effectful_ternary_with_match and
                intent != .replace_chained_ternary_with_match) continue;
            const rw = ternaryToMatchRewrite(allocator, source, diag.line, diag.column, intent, diag.code, result.repairs.items) catch |err| switch (err) {
                error.UnsupportedRefactor => continue,
                else => return err,
            };
            try appendSpanRepairUnique(allocator, source, result, rw);
        }
    }
}

/// ZTS612 canonical_ternary_impure and ZTS621 canonical_ternary_chain: rewrite
/// `cond ? a : b` into an expression-position `match` so it works in const
/// initializers and return positions, where an if/else statement cannot. A pure
/// unchained `?:` is idiomatic under spec 5.4 and is never rewritten.
///
/// Canonical target, when the ternary is the whole initializer of a `const` or
/// the whole operand of a `return`:
///
///     const cond = !!(c);
///     const x = matchTernary(cond).with(true, () => a).otherwise(() => b);
///
/// The `match` scrutinee is a name (spec 5.5), so the repair binds the
/// condition before the statement. Nothing runs between the binding and the
/// statement, so the condition is still the first thing evaluated. In any other
/// position (an object value, an arrow body, an argument, part of a larger
/// expression) the repair is not exact and is refused with
/// `error.UnsupportedRefactor`, which leaves the ternary a flagged hard error.
/// The bound name is fresh in the source and in the other repairs of the pass
/// (`taken`).
///
/// The double-negation `!!cond` is load-bearing for behavior preservation, not
/// cosmetic. A ternary tests the *truthiness* of `cond` (the VM's `if_false`
/// coerces with `toConditionBool`), whereas a `match` boolean-literal arm tests
/// *strict equality* against `true` (`strict_eq`). For a `cond` that is truthy
/// but not the literal `true` (e.g. a non-empty string or non-zero number),
/// `cond ? a : b` yields `a` while a strict boolean match can select `b`.
/// Without coercion, the strict match falls to `otherwise`. `!` also coerces
/// with `toConditionBool` and raises the same bool-error on the same un-coercible
/// values. Thus, `!!cond` reproduces the ternary selection. Both forms evaluate
/// `cond` once.
///
/// `column` is the 1-based column of the `?` token (the location the strict
/// checker reports for a ternary node). From there the condition span is found
/// by scanning back to the nearest enclosing expression boundary, and the
/// then/else spans by scanning forward across the matching `:` and to the end
/// of the else branch. Any span that cannot be bounded with the conservative
/// scanner (an unbalanced bracket, a boundary the scanner does not recognise)
/// is refused with `error.UnsupportedRefactor`, leaving the ternary a flagged
/// hard error rather than risking a behavior-changing splice.
fn ternaryToMatchRewrite(
    allocator: std.mem.Allocator,
    source: []const u8,
    line: u32,
    column: u32,
    intent: RepairIntent,
    diagnostic_code: []const u8,
    taken: []const Repair,
) !Repair {
    var owner: zts.DirectCheckSource = undefined;
    try owner.initCompileInPlace(allocator, allocator, source, "repair.ts");
    defer owner.deinit();
    const authority = MigrationParseAuthority{
        .ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
        .atoms = &owner.atoms,
        .scopes = &owner.parser.scopes,
        .type_store = &owner.parser.type_store,
    };

    const q = lineColToOffset(source, line, column) orelse return error.UnsupportedRefactor;
    if (q >= source.len or source[q] != '?') return error.UnsupportedRefactor;
    // `?.` (optional chain) and `??` (nullish) are not ternaries.
    if (q + 1 < source.len and (source[q + 1] == '.' or source[q + 1] == '?')) return error.UnsupportedRefactor;

    var cond_start = ternaryConditionStart(source, q) orelse return error.UnsupportedRefactor;
    // A `return <ternary>` statement: the backward scan stops at the line/source
    // boundary and sweeps the `return` keyword into the condition. Step past a
    // leading `return ` so the condition is the bare boolean expression.
    cond_start = skipLeadingReturn(source, cond_start, q);
    const colon = ternaryMatchingColon(source, q + 1) orelse return error.UnsupportedRefactor;
    const else_end = ternaryElseEnd(source, colon + 1) orelse return error.UnsupportedRefactor;

    const cond = std.mem.trim(u8, source[cond_start..q], " \t");
    const then_branch = std.mem.trim(u8, source[q + 1 .. colon], " \t");
    const else_branch = std.mem.trim(u8, source[colon + 1 .. else_end], " \t");
    if (cond.len == 0 or then_branch.len == 0 or else_branch.len == 0) return error.UnsupportedRefactor;

    // The repair is exact only when the ternary is the whole value of a
    // statement: the binding then runs where the statement's own evaluation
    // begins, and nothing runs between them. The statement begins the line, or
    // follows a `{` or `;` on the line (`function f() { return c ? a : b; }`,
    // the shape of an arrow function after `replace_arrow_with_function`).
    const real_start = cond_start + leadingSpaces(source[cond_start..q]);
    const line_start = if (std.mem.findScalarLast(u8, source[0..real_start], '\n')) |nl| nl + 1 else 0;
    const line_prefix = source[line_start..real_start];
    var statement_start = line_start + leadingSpaces(line_prefix);
    var separator: []const u8 = "\n";
    var indent: []const u8 = source[line_start..statement_start];
    if (std.mem.findLastAny(u8, line_prefix, "{;")) |boundary| {
        const after_boundary = line_start + boundary + 1;
        statement_start = after_boundary + leadingSpaces(source[after_boundary..real_start]);
        separator = " ";
        indent = "";
    }
    const head = source[statement_start..real_start];
    if (!bindableHead(head)) return error.UnsupportedRefactor;
    if (!endsStatement(source, else_end)) return error.UnsupportedRefactor;

    const name = try freshBindingName(allocator, authority, taken);
    defer allocator.free(name);
    const imported_match_alias = resolvedCoreAlias(authority, "match", false);
    const match_alias = if (imported_match_alias) |alias|
        try allocator.dupe(u8, alias)
    else
        try freshParsedName(allocator, authority, "matchTernary", &.{});
    defer allocator.free(match_alias);

    // Parenthesize the condition: `!!` is unary and binds tighter than the
    // relational/equality operators a condition usually ends in, so `!!a === b`
    // would mis-parse as `(!!a) === b`. `!!(a === b)` coerces the whole
    // condition to a strict boolean, reproducing the ternary's truthiness test.
    const import_prefix: []const u8 = if (imported_match_alias == null)
        "import { match as "
    else
        "";
    const import_suffix: []const u8 = if (imported_match_alias == null)
        " } from \"zttp:core\";\n"
    else
        "";
    const unchanged_prefix: []const u8 = if (imported_match_alias == null) source[0..statement_start] else "";
    const replacement = try allocator.print(
        "{s}{s}{s}{s}const {s} = !!({s});{s}{s}{s}{s}({s}).with(true, () => {s}).otherwise(() => {s})",
        .{
            import_prefix,
            if (imported_match_alias == null) match_alias else "",
            import_suffix,
            unchanged_prefix,
            name,
            cond,
            separator,
            indent,
            head,
            match_alias,
            name,
            then_branch,
            else_branch,
        },
    );
    errdefer allocator.free(replacement);
    const repair_start: usize = if (imported_match_alias == null) 0 else statement_start;
    const original = try allocator.dupe(u8, source[repair_start..else_end]);
    errdefer allocator.free(original);

    return .{
        .intent = intent,
        .diagnostic_code = diagnostic_code,
        .line = line,
        .column = column,
        .start_offset = repair_start,
        .end_offset = else_end,
        .replacement = replacement,
        .original = original,
    };
}

/// The base name of the condition binding. `freshBindingName` adds a number
/// when the source or another repair of the same pass already uses it.
const binding_base_name = "cond";

/// A name that occurs nowhere in `source` as an identifier, and nowhere in the
/// replacement of a repair already collected in this pass (two bindings in one
/// scope must not collide). The caller owns the result.
fn freshBindingName(
    allocator: std.mem.Allocator,
    authority: MigrationParseAuthority,
    taken: []const Repair,
) ![]u8 {
    return freshParsedName(allocator, authority, binding_base_name, taken);
}

fn freshParsedName(
    allocator: std.mem.Allocator,
    authority: MigrationParseAuthority,
    base: []const u8,
    taken: []const Repair,
) ![]u8 {
    var suffix: u32 = 1;
    while (suffix < 10_000) : (suffix += 1) {
        const name = if (suffix == 1)
            try allocator.dupe(u8, base)
        else
            try allocator.print("{s}{d}", .{ base, suffix });
        var is_taken = hasParsedBinding(authority, name);
        for (taken) |repair| {
            if (containsIdentifier(repair.replacement, name)) is_taken = true;
        }
        if (!is_taken) return name;
        allocator.free(name);
    }
    return error.UnsupportedRefactor;
}

fn containsIdentifier(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, name)) |at| : (from = at + 1) {
        const before_ok = at == 0 or !isIdentByte(text[at - 1]);
        const after = at + name.len;
        const after_ok = after >= text.len or !isIdentByte(text[after]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// True when the statement text before a ternary is `return `, `const name = `,
/// `export const name = `, or `const name: T = `: the ternary is then the whole
/// operand or initializer. `repair_validator.zig` checks the same head again
/// on its own, so the two copies guard each other.
fn bindableHead(head: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, head, " \t");
    if (std.mem.eql(u8, trimmed, "return")) return trimmed.len < head.len;
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "export ")) rest = rest["export ".len..];
    if (!std.mem.startsWith(u8, rest, "const ")) return false;
    rest = std.mem.trimStart(u8, rest["const ".len..], " \t");
    var name_len: usize = 0;
    while (name_len < rest.len and isIdentByte(rest[name_len])) name_len += 1;
    if (name_len == 0 or std.ascii.isDigit(rest[0])) return false;
    rest = std.mem.trimStart(u8, rest[name_len..], " \t");
    if (rest.len == 0 or rest[rest.len - 1] != '=') return false;
    const middle = rest[0 .. rest.len - 1];
    if (middle.len == 0) return true;
    if (middle[0] != ':') return false;
    return std.mem.findAny(u8, middle, "=;\n") == null;
}

/// True when only blanks separate `end` from the statement terminator, a line
/// break, or the end of the source.
fn endsStatement(source: []const u8, end: usize) bool {
    var i = end;
    while (i < source.len and (source[i] == ' ' or source[i] == '\t')) i += 1;
    return i >= source.len or source[i] == ';' or source[i] == '\n' or source[i] == '\r';
}

fn leadingSpaces(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return i;
}

/// If `source[start..end)` (after leading whitespace) begins with the `return`
/// keyword followed by whitespace, return the offset just past that whitespace
/// so the ternary condition excludes the keyword. Otherwise return `start`
/// unchanged.
fn skipLeadingReturn(source: []const u8, start: usize, end: usize) usize {
    var i = start + leadingSpaces(source[start..end]);
    const kw = "return";
    if (i + kw.len <= end and std.mem.eql(u8, source[i .. i + kw.len], kw)) {
        const after = i + kw.len;
        if (after < end and (source[after] == ' ' or source[after] == '\t')) {
            i = after;
            while (i < end and (source[i] == ' ' or source[i] == '\t')) i += 1;
            return i;
        }
    }
    return start;
}

/// Find the start offset of a ternary condition, scanning back from the `?` at
/// `q`. The condition runs back to the nearest enclosing expression boundary at
/// bracket depth zero: an assignment `=` (not `==`/`=>`/`<=`/`>=`/`!=`), an
/// open bracket `([{`, a comma, a semicolon, a `return`/`=>` keyword boundary,
/// or the start of the line/source. Brackets and string/template literals are
/// balanced so a boundary character inside them does not terminate the scan.
/// Returns null when the scan cannot find a clean boundary.
fn ternaryConditionStart(source: []const u8, q: usize) ?usize {
    var i: usize = q;
    var depth: i32 = 0;
    while (i > 0) {
        const c = source[i - 1];
        switch (c) {
            ')', ']', '}' => {
                depth += 1;
                i -= 1;
            },
            '(', '[', '{' => {
                if (depth == 0) return i; // boundary: opening bracket
                depth -= 1;
                i -= 1;
            },
            ',', ';' => {
                if (depth == 0) return i;
                i -= 1;
            },
            ':', '?' => {
                // `c == source[i-1]`, so returning `i` starts the condition
                // just after this boundary. A depth-0 `:` belongs to an
                // enclosing ternary (or an object key / label); a depth-0 `?`
                // is an enclosing ternary's `?` whose else-branch contains this
                // one (right-associative chains). The condition of *this*
                // ternary cannot extend back past either.
                if (depth == 0) return i;
                i -= 1;
            },
            '\n' => {
                if (depth == 0) return i;
                i -= 1;
            },
            '"', '\'', '`' => {
                // Skip back over a string/template literal.
                const lit_start = scanStringBack(source, i - 1, c) orelse return null;
                i = lit_start;
            },
            '=' => {
                if (depth != 0) {
                    i -= 1;
                    continue;
                }
                // Distinguish a plain assignment `=` (boundary) from a
                // comparison/arrow operator that is part of the condition.
                const prev: u8 = if (i >= 2) source[i - 2] else 0;
                const next: u8 = if (i < source.len) source[i] else 0;
                const is_compare = prev == '=' or prev == '!' or prev == '<' or prev == '>';
                const is_arrow = next == '>';
                const is_eqeq = next == '=';
                if (is_arrow) {
                    // `=>` is a boundary: the ternary condition is the arrow's
                    // expression body and starts just after the `>` (the `=` is
                    // at i-1, the `>` at i). Without this, `(x) => cond ? a : b`
                    // would sweep `(x) => cond` into the condition, yielding an
                    // always-truthy `match (!!((x) => cond))`.
                    return i + 1;
                }
                if (is_compare or is_eqeq) {
                    i -= 1;
                    continue;
                }
                return i; // plain assignment: condition begins after the `=`
            },
            else => i -= 1,
        }
    }
    if (depth == 0) return 0;
    return null;
}

/// From `start` (the offset just past the `?`), find the offset of the `:`
/// that closes this ternary. Right-associative: the matching colon is the
/// first `:` at the same nesting depth, but a *nested* ternary consumes its own
/// colon, so an inner `?` increments a pending-colon counter. Brackets and
/// string/template literals are balanced. Returns null when no matching colon
/// is found.
fn ternaryMatchingColon(source: []const u8, start: usize) ?usize {
    var i: usize = start;
    var depth: i32 = 0;
    var pending: u32 = 0; // nested ternaries awaiting their own colon
    while (i < source.len) {
        const c = source[i];
        switch (c) {
            '(', '[', '{' => {
                depth += 1;
                i += 1;
            },
            ')', ']', '}' => {
                if (depth == 0) return null;
                depth -= 1;
                i += 1;
            },
            '"', '\'', '`' => {
                const after = scanStringForward(source, i, c) orelse return null;
                i = after;
            },
            '?' => {
                // `?.` and `??` are not nested ternaries.
                if (i + 1 < source.len and (source[i + 1] == '.' or source[i + 1] == '?')) {
                    i += 2;
                    continue;
                }
                if (depth == 0) pending += 1;
                i += 1;
            },
            ':' => {
                if (depth == 0) {
                    if (pending == 0) return i;
                    pending -= 1;
                }
                i += 1;
            },
            ';', '\n' => {
                if (depth == 0) return null; // unterminated on this statement
                i += 1;
            },
            else => i += 1,
        }
    }
    return null;
}

/// From `start` (just past the closing `:`), find the exclusive end of the
/// else branch: the first boundary at depth zero (`,` `;` `)` `]` `}` newline,
/// or end of source). Brackets and string/template literals are balanced.
fn ternaryElseEnd(source: []const u8, start: usize) ?usize {
    var i: usize = start;
    var depth: i32 = 0;
    while (i < source.len) {
        const c = source[i];
        switch (c) {
            '(', '[', '{' => {
                depth += 1;
                i += 1;
            },
            ')', ']', '}' => {
                if (depth == 0) return i;
                depth -= 1;
                i += 1;
            },
            '"', '\'', '`' => {
                const after = scanStringForward(source, i, c) orelse return null;
                i = after;
            },
            ',', ';', '\n' => {
                if (depth == 0) return i;
                i += 1;
            },
            else => i += 1,
        }
    }
    return i;
}

/// Scan forward over a string or template literal that opens at `open`
/// (`source[open] == quote`). Returns the offset just past the closing quote,
/// or null when unterminated. Template literals (`` ` ``) only track escapes,
/// not nested `${...}` interpolations: a `${...}` cannot contain an unbalanced
/// closing backtick, so for the bracket/colon scans above treating the whole
/// template as opaque is sufficient and conservative.
fn scanStringForward(source: []const u8, open: usize, quote: u8) ?usize {
    var i: usize = open + 1;
    var escaped = false;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (c == '\\') {
            escaped = true;
            continue;
        }
        if (c == quote) return i + 1;
    }
    return null;
}

/// Scan backward over a string or template literal whose closing quote is at
/// `close` (`source[close] == quote`). Returns the offset of the opening quote,
/// or null when the literal cannot be bounded (an escaped opener mid-scan makes
/// a backward scan ambiguous, so refuse). Conservative: any backslash before
/// the matching opener aborts the scan.
fn scanStringBack(source: []const u8, close: usize, quote: u8) ?usize {
    var i: usize = close;
    while (i > 0) {
        i -= 1;
        if (source[i] == quote) {
            // Count preceding backslashes; an odd count means this quote is
            // escaped and is not the opener. A backward scan cannot resolve
            // that cheaply, so refuse.
            var bs: usize = 0;
            var j = i;
            while (j > 0 and source[j - 1] == '\\') : (j -= 1) bs += 1;
            if (bs % 2 == 0) return i;
            return null;
        }
        if (source[i] == '\n') return null;
    }
    return null;
}

/// True when `text` has balanced `()`, `[]`, and `{}` delimiters and no
/// unterminated string/template literal. Used to detect an expression that does
/// not finish on its own line, so a single-line rewrite refuses it instead of
/// silently truncating. Strings are skipped with the `scanStringForward`
/// idiom, so a delimiter inside a literal does not count.
fn delimitersBalanced(text: []const u8) bool {
    var depth: i32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        switch (c) {
            '(', '[', '{' => {
                depth += 1;
                i += 1;
            },
            ')', ']', '}' => {
                depth -= 1;
                if (depth < 0) return false;
                i += 1;
            },
            '"', '\'', '`' => {
                i = scanStringForward(text, i, c) orelse return false;
            },
            else => i += 1,
        }
    }
    return depth == 0;
}

fn appendSpanRepairUnique(
    allocator: std.mem.Allocator,
    source: []const u8,
    result: *Result,
    repair: Repair,
) !void {
    var owned = repair;
    // A span producer computes its own offsets and knows nothing about lines.
    // The line is filled here so every repair reports a position, whichever
    // side built it - the wire, the rewrite trace, and the M4 law check all
    // read one.
    if (owned.line == 0) owned.line = offsetLine(source, owned.start_offset);
    if (owned.column == 0) owned.column = 1;
    for (result.repairs.items) |existing| {
        if (existing.start_offset == owned.start_offset and existing.end_offset == owned.end_offset) {
            freeRepairOwned(allocator, &owned);
            return;
        }
    }
    result.repairs.append(allocator, owned) catch |err| {
        freeRepairOwned(allocator, &owned);
        return err;
    };
}

/// Select the subset of `rewrites` that can be applied together in one pass:
/// drop any rewrite whose span is strictly contained in another (apply the
/// inner one first, post-order), and any whose span overlaps another without
/// nesting (ambiguous; leave for a later pass). The fixed-point loop re-derives
/// rewrites against the new source each pass, so a dropped outer rewrite is
/// retried once its inner children are resolved. The returned slice borrows
/// from `rewrites`; the caller owns the backing list.
fn selectNonOverlapping(
    allocator: std.mem.Allocator,
    rewrites: []const Repair,
) ![]const Repair {
    var keep: std.ArrayListUnmanaged(Repair) = .empty;
    errdefer keep.deinit(allocator);
    outer: for (rewrites, 0..) |a, i| {
        for (rewrites, 0..) |b, j| {
            if (i == j) continue;
            const a_contains_b = a.start_offset <= b.start_offset and b.end_offset <= a.end_offset;
            const b_contains_a = b.start_offset <= a.start_offset and a.end_offset <= b.end_offset;
            const disjoint = a.end_offset <= b.start_offset or b.end_offset <= a.start_offset;
            // `a` is dropped this pass when it strictly contains another span:
            // apply the inner one first (post-order), retry `a` next pass once
            // its child is resolved.
            if (a_contains_b and !b_contains_a) continue :outer;
            // Partial overlap with neither containing the other is ambiguous;
            // keep only the earlier-starting span this pass so the result is
            // deterministic. (Equal spans are de-duplicated before this point.)
            if (!disjoint and !a_contains_b and !b_contains_a and a.start_offset > b.start_offset) continue :outer;
        }
        try keep.append(allocator, a);
    }
    return keep.toOwnedSlice(allocator);
}

/// Keep only repairs whose registered method discharges the exact splice.
/// This is the shared authority for the normalizer and single-intent apply
/// path: a planned row or an undecided kernel term is not an edit.
fn selectValidated(
    allocator: std.mem.Allocator,
    source: []const u8,
    repairs: []const Repair,
    virtual_path: []const u8,
    sql_schema_path: ?[]const u8,
    policy_source: ?[]const u8,
    import_reader: ?precompile_imports.ImportReader,
) ![]const Repair {
    var keep: std.ArrayListUnmanaged(Repair) = .empty;
    errdefer keep.deinit(allocator);
    for (repairs) |repair| {
        if (!repairPolicy.isGradable(repair.intent)) continue;
        var one = [_]Repair{repair};
        const candidate = applyRepairs(allocator, source, &one) catch |err| switch (err) {
            error.OverlappingRepairs,
            error.StaleRepair,
            error.RepairOutOfBounds,
            => continue,
            else => return err,
        };
        defer allocator.free(candidate);
        const discharge = if (repair.intent == .replace_chained_ternary_with_match) blk: {
            var capture = SpanValidationCapture{
                .allocator = allocator,
                .source = source,
                .candidate = candidate,
                .repair = repair,
            };
            var candidate_check = try precompile.runCheckOnlyFromSourceWithOptions(
                allocator,
                candidate,
                virtual_path,
                .{
                    .sql_schema_path = sql_schema_path,
                    .policy_source = policy_source,
                    .json_mode = true,
                    .import_reader = import_reader,
                    .analysis_observer = capture.observer(),
                },
            );
            defer candidate_check.deinit(allocator);
            if (candidate_check.analyzer_error) |err| return err;
            const hard_errors = candidate_check.parse_errors + candidate_check.link_errors +
                candidate_check.type_errors + candidate_check.bool_errors;
            if (hard_errors != 0) continue;
            break :blk capture.discharge;
        } else try repairPolicy.validateSpanApplication(
            allocator,
            repair.intent,
            repair.diagnostic_code,
            source,
            candidate,
            repair.start_offset,
            repair.end_offset,
            repair.original,
            repair.replacement,
            repair.line,
        );
        switch (discharge) {
            .equivalent => try keep.append(allocator, repair),
            else => {},
        }
    }
    return keep.toOwnedSlice(allocator);
}

const SpanValidationCapture = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    candidate: []const u8,
    repair: Repair,
    discharge: repairPolicy.Discharge = .{ .undecided = "the candidate analysis did not run" },

    fn observe(raw: *anyopaque, analysis: precompile.AnalysisView) error{OutOfMemory}!void {
        const self: *SpanValidationCapture = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, analysis.source, self.candidate)) return;
        self.discharge = try repairPolicy.validateSpanApplicationWithSource(
            self.allocator,
            self.repair.intent,
            self.repair.diagnostic_code,
            self.source,
            self.candidate,
            self.repair.start_offset,
            self.repair.end_offset,
            self.repair.original,
            self.repair.replacement,
            self.repair.line,
            .{
                .module_path = analysis.module_path,
                .source = analysis.source,
                .ir_view = analysis.ir_view,
                .atoms = analysis.atoms,
                .scopes = analysis.scopes,
                .type_store = analysis.type_store,
                .module_facts = analysis.module_facts,
                .type_env = analysis.type_env,
            },
        );
    }

    fn observer(self: *SpanValidationCapture) precompile.AnalysisObserver {
        return .{ .context = self, .on_analysis = observe };
    }
};

pub fn simulateRepairs(
    allocator: std.mem.Allocator,
    file: []const u8,
    result: *const Result,
) !SimulationSummary {
    const source = try zts.file_io.readFile(allocator, file, 10 * 1024 * 1024);
    defer allocator.free(source);

    return simulateRepairsFromSource(allocator, source, file, result);
}

/// Simulate repairs against pre-read source while retaining its project path.
/// The captured source supplies both repair input and the simulation baseline.
pub fn simulateRepairsFromSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    result: *const Result,
) !SimulationSummary {
    const proposed = try applyRepairs(allocator, source, result.repairs.items);
    defer allocator.free(proposed);

    var simulation = try edit_simulate.simulate(allocator, .{
        .file = virtual_path,
        .content = proposed,
        .before = source,
    });
    defer simulation.deinit(allocator);

    return .{
        .ok = simulation.new_count == 0,
        .total = simulation.total,
        .new_count = simulation.new_count,
        .preexisting_count = simulation.preexisting_count,
    };
}

// ---------------------------------------------------------------------------
// Fixed-point normalizer
// ---------------------------------------------------------------------------

/// Backstop on the rewrite loop. Each pass strictly reduces the count of
/// canonical-band diagnostics, so a real handler converges in a handful of
/// passes; the cap only defends against a future refactor that fails to reduce
/// the measure (which must never silently report `canonical`). Hitting the cap
/// leaves `converged = false`.
pub const max_normalize_iterations: u32 = 64;

fn isCanonicalBandCode(code: []const u8) bool {
    return zts.PolicyCatalog.isCanonicalProfileCode(code);
}

pub const NormalizeResult = struct {
    /// The handler source after reaching the rewrite fixed point. Owned.
    canonical_source: []u8,
    /// Ordered intents applied across all passes (one per rewritten node).
    rewrite_trace: std.ArrayListUnmanaged(RepairIntent) = .empty,
    /// True when the loop reached a fixed point (no refactor fired) rather than
    /// hitting the iteration cap or aborting on a per-pass gate.
    converged: bool,
    /// True iff zero canonical-band diagnostics at `error` severity remain in
    /// `canonical_source`. Distinct from `converged`: a handler with an
    /// unrewritten ternary converges (no refactor fires) yet is not fully
    /// canonical.
    ///
    /// Advisories do not deny it. Spec 4.2.1: a non-idiomatic spelling "is
    /// never an error and never fails a build", and a row whose precondition
    /// fails emits no rewrite, so a file carrying one has nothing left to
    /// apply - which is what Canonical Normal Form means. Counting advisories
    /// here made `--write` refuse a legal program for a preference it could
    /// not act on. The progress measure inside the loop (`countBand`) still
    /// counts every band diagnostic, because a rewrite that clears an advisory
    /// has made progress and the loop must not read it as a stall.
    fully_canonical: bool,
    /// Passes actually run.
    iterations: u32,
    /// Canonical-band diagnostics at `error` severity still present after
    /// normalization (0 when `fully_canonical`).
    residual: u32,
    /// Owned details for every remaining canonical-profile diagnostic,
    /// advisories included. This is the reporting channel, so it is wider than
    /// `residual`: a client that reads only the count would never learn the
    /// preference the profile named.
    residual_diagnostics: std.ArrayListUnmanaged(ResidualDiagnostic) = .empty,
    /// True when the canonical formatter printed `canonical_source`. A false
    /// here is not a rewrite failure: the printer covers constructs one at a
    /// time and refuses the rest, so the bytes are the rewrite fixed point in
    /// the layout the author wrote.
    printed: bool,
    /// Why the formatter refused, when it did. Reported rather than dropped so
    /// a gate names the construct instead of the file alone.
    printer_refusal: ?zts.printer.Refusal = null,
    /// True when `canonical_source` differs from the bytes handed in. The
    /// verdict `--check` reads: a file that needed no rewrite can still need a
    /// layout, and an iteration count cannot see that.
    changed: bool,

    pub fn deinit(self: *NormalizeResult, allocator: std.mem.Allocator) void {
        allocator.free(self.canonical_source);
        self.rewrite_trace.deinit(allocator);
        for (self.residual_diagnostics.items) |*diag| diag.deinit(allocator);
        self.residual_diagnostics.deinit(allocator);
        self.* = undefined;
    }
};

pub const ResidualDiagnostic = struct {
    code: []u8,
    severity: []u8,
    message: []u8,
    file: []u8,
    line: u32,
    column: u32,
    suggestion: ?[]u8,
    repair_intent: ?[]const u8,
    reason: []const u8,

    pub fn deinit(self: *ResidualDiagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        allocator.free(self.severity);
        allocator.free(self.message);
        allocator.free(self.file);
        if (self.suggestion) |s| allocator.free(s);
        self.* = undefined;
    }
};

/// Normalize a handler file: read it, then drive `normalizeSource`.
pub fn normalize(allocator: std.mem.Allocator, file: []const u8) !NormalizeResult {
    return normalizeWithSchema(allocator, file, null);
}

/// `normalize` for a handler whose analysis needs a SQL schema. A `zttp:sql`
/// query is type-checked against the schema, so without one every pass fails
/// with `MissingSqlSchema` and the file cannot be normalized at all - it is not
/// that the file resists rewriting, it is that the analysis never ran.
pub fn normalizeWithSchema(
    allocator: std.mem.Allocator,
    file: []const u8,
    sql_schema_path: ?[]const u8,
) !NormalizeResult {
    const source = try zts.file_io.readFile(allocator, file, 10 * 1024 * 1024);
    defer allocator.free(source);
    var ctx = try project_config_mod.discoverAnalysisContext(allocator, file, null);
    defer ctx.deinit(allocator);
    const policy_source = try ctx.readPolicySource(allocator);
    defer if (policy_source) |src| allocator.free(src);
    return normalizeSourceWithOptions(allocator, source, file, .{
        .sql_schema_path = sql_schema_path orelse ctx.sqlite,
        .policy_source = policy_source,
    });
}

/// Reduce `source` to its Canonical Normal Form by applying every available
/// canonical refactor to a fixed point. Confluent and terminating: at most one
/// refactor applies per source line per pass (`applyRefactors` rejects
/// overlaps), every emitted refactor is a closed-form local rewrite whose
/// output carries no refactorable node of the same kind, and each pass strictly
/// reduces the canonical-diagnostic measure. A per-pass `edit_simulate` gate
/// rejects any pass that would introduce a new violation.
pub fn normalizeSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
) !NormalizeResult {
    return normalizeSourceWithSchema(allocator, source, virtual_path, null);
}

/// What a caller wants out of a normalize run.
pub const NormalizeOptions = struct {
    sql_schema_path: ?[]const u8 = null,
    policy_source: ?[]const u8 = null,
    /// Run the canonical formatter over the rewrite fixed point.
    ///
    /// A caller that presents the result as its own edit turns this off. The
    /// aggregate proof gate in `packages/pi` is that caller: it normalizes a
    /// candidate and writes the result back as the model's edit, so with layout
    /// on, one `let` the model should have written `const` came back as a
    /// whole-file reindent. The check it uses to detect a rewrite - the bytes
    /// changed - is true for almost every file once layout runs.
    layout: bool = true,
    import_reader: ?precompile_imports.ImportReader = null,
};

const LegacyBatchEdit = struct {
    start: usize,
    end: usize,
    replacement: []u8,
    intent: RepairIntent,
};

const LegacyBatch = struct {
    source: []u8,
    intents: std.ArrayListUnmanaged(RepairIntent) = .empty,
    check: precompile.CheckResult,

    fn deinit(self: *LegacyBatch, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        self.intents.deinit(allocator);
        self.check.deinit(allocator);
        self.* = undefined;
    }
};

const LegacyMigrationOutcome = union(enum) {
    no_forms: ?precompile.CheckResult,
    refused,
    migrated: LegacyBatch,
};

const TypedMigrationCapture = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    evidence: std.ArrayListUnmanaged(repairPolicy.MigrationTypedDiagnosticEvidence) = .empty,

    fn deinit(self: *TypedMigrationCapture) void {
        for (self.evidence.items) |item| {
            self.allocator.free(item.nominal_name);
            if (item.brand_name) |brand_name| self.allocator.free(brand_name);
            self.allocator.free(item.module_path);
        }
        self.evidence.deinit(self.allocator);
    }

    fn observe(raw: *anyopaque, analysis: precompile.AnalysisView) error{OutOfMemory}!void {
        const self: *TypedMigrationCapture = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, analysis.source, self.source)) return;
        const digest = repairPolicy.migrationSourceDigest(self.source);
        for (analysis.type_diagnostics) |diagnostic| {
            const nominal = diagnostic.nominal_migration orelse continue;
            var retained: ?zts.parser.type_syntax.LegacyNominalInitializer = null;
            for (analysis.type_store.legacy_nominal_initializers.items) |record| {
                if (record.declaration == nominal.declaration) retained = record;
            }
            const record = retained orelse continue;
            const location = analysis.ir_view.getLoc(nominal.declaration) orelse continue;
            const nominal_name = try self.allocator.dupe(u8, nominal.nominal_name);
            errdefer self.allocator.free(nominal_name);
            const brand_name = if (nominal.brand_name) |name| try self.allocator.dupe(u8, name) else null;
            errdefer if (brand_name) |name| self.allocator.free(name);
            const module_path = try self.allocator.dupe(u8, nominal.module_path);
            errdefer self.allocator.free(module_path);
            try self.evidence.append(self.allocator, .{
                .code = "ZTS200",
                .intent = .wrap_implicit_nominal_initializer,
                .line = location.line,
                .start_offset = record.initializer_span.start,
                .end_offset = record.initializer_span.end,
                .source_digest = digest,
                .declaration_span = record.declaration_span,
                .binding_span = record.binding_span,
                .annotation_span = record.annotation_span,
                .initializer_span = record.initializer_span,
                .nominal_name = nominal_name,
                .brand_name = brand_name,
                .module_path = module_path,
                .nominal_declaration_start = nominal.nominal_declaration_start,
                .base = nominal.base,
            });
        }
    }

    fn observer(self: *TypedMigrationCapture) precompile.AnalysisObserver {
        return .{ .context = self, .on_analysis = observe };
    }
};

const MigrationValidationCapture = struct {
    allocator: std.mem.Allocator,
    original_source: []const u8,
    original_ir_view: zts.IrView,
    original_atoms: *zts.AtomTable,
    original_scopes: *const zts.parser.ScopeAnalyzer,
    original_store: *const zts.parser.type_syntax.Store,
    declarations: []const zts.parser.type_syntax.Declaration,
    asserts: []const zts.parser.type_syntax.LegacyAssertRepair,
    matches: []const zts.parser.type_syntax.LegacyMatchRepair,
    match_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    typed_source: []const u8,
    typed_diagnostics: []const repairPolicy.MigrationTypedDiagnosticEvidence,
    candidate_source: []const u8,
    intents: []const RepairIntent,
    observed: bool = false,
    validated: bool = false,

    fn observe(raw: *anyopaque, analysis: precompile.AnalysisView) error{OutOfMemory}!void {
        const self: *MigrationValidationCapture = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, analysis.source, self.candidate_source)) return;
        self.observed = true;
        const input = repairPolicy.MigrationSourceInput{
            .original = .{
                .source = self.original_source,
                .ir_view = self.original_ir_view,
                .atoms = self.original_atoms,
                .scopes = self.original_scopes,
                .type_store = self.original_store,
                .declarations = self.declarations,
                .asserts = self.asserts,
                .matches = self.matches,
                .match_arms = self.match_arms,
            },
            .typed_source = self.typed_source,
            .typed_diagnostics = self.typed_diagnostics,
            .candidate = .{
                .module_path = analysis.module_path,
                .source = analysis.source,
                .ir_view = analysis.ir_view,
                .atoms = analysis.atoms,
                .scopes = analysis.scopes,
                .type_store = analysis.type_store,
                .module_facts = analysis.module_facts,
                .type_env = analysis.type_env,
            },
        };
        const requested = if (self.intents.len > 0) self.intents[0] else return;
        self.validated = switch (try repairPolicy.validateMigrationApplication(
            self.allocator,
            requested,
            self.original_source,
            self.candidate_source,
            input,
        )) {
            .equivalent => true,
            else => false,
        };
    }

    fn observer(self: *MigrationValidationCapture) precompile.AnalysisObserver {
        return .{ .context = self, .on_analysis = observe };
    }
};

const PatternBinding = struct {
    name: []u8,
    path: []u8,
};

const PatternMigration = struct {
    text: []u8,
    bindings: std.ArrayListUnmanaged(PatternBinding) = .empty,

    fn deinit(self: *PatternMigration, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        for (self.bindings.items) |binding| {
            allocator.free(binding.name);
            allocator.free(binding.path);
        }
        self.bindings.deinit(allocator);
        self.* = undefined;
    }
};

fn appendPatternBinding(
    allocator: std.mem.Allocator,
    bindings: *std.ArrayListUnmanaged(PatternBinding),
    name: []const u8,
    path: []const u8,
) !void {
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    try bindings.append(allocator, .{ .name = owned_name, .path = owned_path });
}

fn simpleIdentifier(text: []const u8) bool {
    if (text.len == 0 or !isIdentStart(text[0])) return false;
    for (text[1..]) |c| if (!isIdentByte(c)) return false;
    return true;
}

fn patternFieldPath(allocator: std.mem.Allocator, base: []const u8, key: []const u8) ![]u8 {
    if (simpleIdentifier(key)) return allocator.print("{s}.{s}", .{ base, key });
    return allocator.print("{s}[{s}]", .{ base, key });
}

const MigrationParseAuthority = struct {
    ir_view: zts.IrView,
    atoms: *zts.AtomTable,
    scopes: *const zts.parser.ScopeAnalyzer,
    type_store: *const zts.parser.type_syntax.Store,
};

fn resolvedCoreAlias(
    capabilities: MigrationParseAuthority,
    export_name: []const u8,
    type_only: bool,
) ?[]const u8 {
    if (type_only) {
        for (capabilities.type_store.type_only_modules.items) |module| {
            if (module.kind != .import_type) continue;
            const specifier = capabilities.type_store.typeOnlySpecifier(module) orelse continue;
            if (!std.mem.eql(u8, specifier, "zttp:core")) continue;
            for (capabilities.type_store.typeOnlyBindings(module)) |binding| {
                if (std.mem.eql(u8, binding.imported_span.text(capabilities.type_store.source), export_name)) {
                    return binding.local_span.text(capabilities.type_store.source);
                }
            }
        }
        return null;
    }
    for (0..capabilities.ir_view.nodeCount()) |index| {
        const node: zts.parser.NodeIndex = @intCast(index);
        if (capabilities.ir_view.getTag(node) != .import_decl) continue;
        const declaration = capabilities.ir_view.getImportDecl(node) orelse continue;
        const module = capabilities.ir_view.getString(declaration.module_idx) orelse continue;
        if (!std.mem.eql(u8, module, "zttp:core")) continue;
        for (0..declaration.specifiers_count) |offset| {
            const specifier_node = capabilities.ir_view.getListIndex(declaration.specifiers_start, @intCast(offset));
            const specifier = capabilities.ir_view.getImportSpec(specifier_node) orelse continue;
            const imported = capabilities.atoms.getName(@fromBackingInt(@intCast(specifier.imported_atom))) orelse continue;
            if (!std.mem.eql(u8, imported, export_name)) continue;
            return capabilities.atoms.getName(@fromBackingInt(@intCast(specifier.local_binding.name_atom)));
        }
    }
    return null;
}

fn hasParsedBinding(capabilities: MigrationParseAuthority, name: []const u8) bool {
    for (capabilities.scopes.scopes.items) |scope| {
        for (scope.bindings.items) |binding| {
            if (std.mem.eql(u8, binding.name, name)) return true;
        }
    }
    return false;
}

fn hasModuleParsedBinding(capabilities: MigrationParseAuthority, name: []const u8) bool {
    if (capabilities.scopes.scopes.items.len == 0) return false;
    for (capabilities.scopes.scopes.items[0].bindings.items) |binding| {
        if (std.mem.eql(u8, binding.name, name)) return true;
    }
    return false;
}

fn nodeSource(source: []const u8, view: zts.IrView, node: zts.parser.NodeIndex) ?[]const u8 {
    const location = view.getLoc(node) orelse return null;
    const span = location.span();
    if (span.start > span.end or span.end > source.len) return null;
    return source[span.start..span.end];
}

const PatternDescriptor = struct {
    alias: []const u8,
    used: bool = false,
};

fn appendStructuredPattern(
    allocator: std.mem.Allocator,
    output: *std.ArrayListUnmanaged(u8),
    bindings: *std.ArrayListUnmanaged(PatternBinding),
    capabilities: MigrationParseAuthority,
    node: zts.parser.NodeIndex,
    path: []const u8,
    descriptor: *PatternDescriptor,
) !void {
    const view = capabilities.ir_view;
    switch (view.getTag(node) orelse return error.UnsupportedRefactor) {
        .match_pattern => {
            const object = view.getMatchPattern(node) orelse return error.UnsupportedRefactor;
            try output.appendSlice(allocator, "{ ");
            var emitted = false;
            for (0..object.props_count) |offset| {
                const property_node = view.getListIndex(object.props_start, @intCast(offset));
                const property = view.getProperty(property_node) orelse return error.UnsupportedRefactor;
                const key = nodeSource(capabilities.type_store.source, view, property.key) orelse return error.UnsupportedRefactor;
                const field_path = try patternFieldPath(allocator, path, key);
                defer allocator.free(field_path);
                if (view.getTag(property.value) == .identifier) {
                    const binding = view.getBinding(property.value) orelse return error.UnsupportedRefactor;
                    const binding_name = capabilities.atoms.getName(@fromBackingInt(@intCast(binding.name_atom))) orelse return error.UnsupportedRefactor;
                    try appendPatternBinding(allocator, bindings, binding_name, field_path);
                    continue;
                }
                if (emitted) try output.appendSlice(allocator, ", ");
                emitted = true;
                try output.print(allocator, "{s}: ", .{key});
                if (property.value == zts.parser.null_node) {
                    descriptor.used = true;
                    try output.print(allocator, "{s}.present", .{descriptor.alias});
                } else {
                    try appendStructuredPattern(allocator, output, bindings, capabilities, property.value, field_path, descriptor);
                }
            }
            try output.appendSlice(allocator, " }");
        },
        .array_pattern => {
            const array = view.getArray(node) orelse return error.UnsupportedRefactor;
            try output.append(allocator, '[');
            for (0..array.elements_count) |offset| {
                if (offset > 0) try output.appendSlice(allocator, ", ");
                const element = view.getListIndex(array.elements_start, @intCast(offset));
                if (element == zts.parser.null_node) {
                    descriptor.used = true;
                    try output.print(allocator, "{s}.any", .{descriptor.alias});
                } else {
                    const item_path = try allocator.print("{s}[{d}]", .{ path, offset });
                    defer allocator.free(item_path);
                    try appendStructuredPattern(allocator, output, bindings, capabilities, element, item_path, descriptor);
                }
            }
            try output.append(allocator, ']');
        },
        .match_type_test => {
            const test_kind = (view.getMatchTypeTest(node) orelse return error.UnsupportedRefactor).kind;
            const name = switch (test_kind) {
                .boolean => "boolean",
                .number => "number",
                .string => "string",
                .array => "array",
                .dict => "Dict",
                .bytes => "Bytes",
            };
            descriptor.used = true;
            try output.print(allocator, "{s}.{s}", .{ descriptor.alias, name });
        },
        .lit_int, .lit_float, .lit_string, .lit_bool, .lit_null, .lit_undefined => {
            try output.appendSlice(allocator, nodeSource(capabilities.type_store.source, view, node) orelse return error.UnsupportedRefactor);
        },
        else => return error.UnsupportedRefactor,
    }
}

fn freshCallbackName(
    allocator: std.mem.Allocator,
    capabilities: MigrationParseAuthority,
    next_suffix: *usize,
) ![]u8 {
    while (true) {
        const suffix = next_suffix.*;
        next_suffix.* += 1;
        const name = if (suffix == 1)
            try allocator.dupe(u8, "matchValue")
        else
            try allocator.print("matchValue{d}", .{suffix});
        if (!hasParsedBinding(capabilities, name)) return name;
        allocator.free(name);
    }
}

fn appendLegacyMatchReplacement(
    allocator: std.mem.Allocator,
    source: []const u8,
    all_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    record: zts.parser.type_syntax.LegacyMatchRepair,
    match_alias: []const u8,
    descriptor: *PatternDescriptor,
    capabilities: MigrationParseAuthority,
    next_callback_suffix: *usize,
) anyerror![]u8 {
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.print(allocator, "{s}({s})", .{ match_alias, record.subject_span.text(source) });
    var default_body: ?[]u8 = null;
    defer if (default_body) |body| allocator.free(body);
    const arms_start: usize = record.arms.start;
    const arms_end = arms_start + record.arms.count;
    if (arms_end > all_arms.len) return error.UnsupportedRefactor;
    for (all_arms[arms_start..arms_end]) |arm| {
        if (arm.pattern_span == null) {
            default_body = try renderNestedMatches(allocator, source, all_arms, arm.body_span, match_alias, descriptor, capabilities, next_callback_suffix);
            continue;
        }
        var pattern = PatternMigration{ .text = &.{} };
        defer pattern.deinit(allocator);
        var pattern_output: std.ArrayListUnmanaged(u8) = .empty;
        errdefer pattern_output.deinit(allocator);
        const callback_name = try freshCallbackName(allocator, capabilities, next_callback_suffix);
        defer allocator.free(callback_name);
        try appendStructuredPattern(allocator, &pattern_output, &pattern.bindings, capabilities, arm.pattern_node, callback_name, descriptor);
        pattern.text = try pattern_output.toOwnedSlice(allocator);
        try output.print(allocator, ".with({s}, ", .{pattern.text});
        const body = try renderNestedMatches(allocator, source, all_arms, arm.body_span, match_alias, descriptor, capabilities, next_callback_suffix);
        defer allocator.free(body);
        if (pattern.bindings.items.len == 0) {
            try output.print(allocator, "() => {s})", .{body});
        } else {
            try output.print(allocator, "({s}) => {{ ", .{callback_name});
            for (pattern.bindings.items) |binding| {
                try output.print(allocator, "const {s} = {s}; ", .{ binding.name, binding.path });
            }
            try output.print(allocator, "return {s}; }})", .{body});
        }
    }
    if (default_body) |body| {
        try output.print(allocator, ".otherwise(() => {s})", .{body});
    } else {
        try output.appendSlice(allocator, ".exhaustive()");
    }
    return output.toOwnedSlice(allocator);
}

fn renderNestedMatches(
    allocator: std.mem.Allocator,
    source: []const u8,
    all_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    span: zts.parser.type_syntax.Span,
    match_alias: []const u8,
    descriptor: *PatternDescriptor,
    capabilities: MigrationParseAuthority,
    next_callback_suffix: *usize,
) anyerror![]u8 {
    var edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (edits.items) |edit| allocator.free(edit.replacement);
        edits.deinit(allocator);
    }
    for (capabilities.type_store.legacy_match_repairs.items, 0..) |record, record_index| {
        if (record.full_span.start < span.start or record.full_span.end > span.end) continue;
        var nested_in_other = false;
        for (capabilities.type_store.legacy_match_repairs.items, 0..) |other, other_index| {
            if (record_index == other_index) continue;
            if (other.full_span.start >= span.start and other.full_span.end <= span.end and
                other.full_span.start <= record.full_span.start and record.full_span.end <= other.full_span.end)
            {
                nested_in_other = true;
                break;
            }
        }
        if (nested_in_other) continue;
        try edits.append(allocator, .{
            .start = record.full_span.start - span.start,
            .end = record.full_span.end - span.start,
            .replacement = try appendLegacyMatchReplacement(
                allocator,
                source,
                all_arms,
                record,
                match_alias,
                descriptor,
                capabilities,
                next_callback_suffix,
            ),
            .intent = .replace_legacy_match,
        });
    }
    const raw = span.text(source);
    if (edits.items.len == 0) return allocator.dupe(u8, std.mem.trim(u8, raw, " \t\r"));
    const rendered = try applyLegacyBatchEdits(allocator, raw, edits.items, "");
    defer allocator.free(rendered);
    return allocator.dupe(u8, std.mem.trim(u8, rendered, " \t\r"));
}

fn applyLegacyBatchEdits(
    allocator: std.mem.Allocator,
    source: []const u8,
    edits: []LegacyBatchEdit,
    prefix: []const u8,
) ![]u8 {
    std.mem.sort(LegacyBatchEdit, edits, {}, struct {
        fn lessThan(_: void, a: LegacyBatchEdit, b: LegacyBatchEdit) bool {
            return a.start < b.start;
        }
    }.lessThan);
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, prefix);
    var cursor: usize = 0;
    for (edits) |edit| {
        if (edit.start < cursor or edit.end > source.len) return error.OverlappingRepairs;
        try output.appendSlice(allocator, source[cursor..edit.start]);
        try output.appendSlice(allocator, edit.replacement);
        cursor = edit.end;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return output.toOwnedSlice(allocator);
}

fn readNormalizationDependency(
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: ?precompile_imports.ImportReader,
) ![]u8 {
    if (reader) |custom| return custom.read(custom.context, allocator, path);
    return zts.file_io.readFile(allocator, path, 10 * 1024 * 1024);
}

fn dependenciesAreNormalized(
    allocator: std.mem.Allocator,
    authority: MigrationParseAuthority,
    path: []const u8,
    reader: ?precompile_imports.ImportReader,
    depth: u8,
) !bool {
    if (depth >= precompile_imports.max_import_depth) return false;
    var specifiers: std.ArrayListUnmanaged([]const u8) = .empty;
    defer specifiers.deinit(allocator);
    for (0..authority.ir_view.nodeCount()) |index| {
        const node: zts.parser.NodeIndex = @intCast(index);
        if (authority.ir_view.getTag(node) != .import_decl) continue;
        const declaration = authority.ir_view.getImportDecl(node) orelse continue;
        try specifiers.append(allocator, authority.ir_view.getString(declaration.module_idx) orelse continue);
    }
    for (authority.type_store.type_only_modules.items) |module| {
        if (module.kind != .import_type) continue;
        try specifiers.append(allocator, authority.type_store.typeOnlySpecifier(module) orelse continue);
    }
    for (specifiers.items) |specifier| {
        if (!std.mem.startsWith(u8, specifier, "./") and !std.mem.startsWith(u8, specifier, "../")) continue;
        const base = std.fs.path.dirname(path) orelse ".";
        const resolved = try precompile_imports.resolveCheckImportPath(allocator, base, specifier);
        defer allocator.free(resolved);
        const dependency = readNormalizationDependency(allocator, resolved, reader) catch return false;
        defer allocator.free(dependency);
        var owner: zts.DirectCheckSource = undefined;
        owner.initCompileInPlace(allocator, allocator, dependency, resolved) catch return false;
        defer owner.deinit();
        const records = owner.legacyRepairRecords();
        for (records.declarations) |declaration| {
            const keyword = declaration.keyword_span.text(dependency);
            if (std.mem.eql(u8, keyword, "structural") or std.mem.eql(u8, keyword, "nominal")) return false;
        }
        if (records.asserts.len > 0 or records.matches.len > 0) return false;
        if (owner.acceptedCapabilities() == null) return false;
        const nested = MigrationParseAuthority{
            .ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
            .atoms = &owner.atoms,
            .scopes = &owner.parser.scopes,
            .type_store = &owner.parser.type_store,
        };
        if (!try dependenciesAreNormalized(allocator, nested, resolved, reader, depth + 1)) return false;
    }
    return true;
}

fn migrateLegacyBatch(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    import_reader: ?precompile_imports.ImportReader,
    sql_schema_path: ?[]const u8,
    policy_source: ?[]const u8,
) !LegacyMigrationOutcome {
    var owner: zts.DirectCheckSource = undefined;
    try owner.initCompileInPlace(allocator, allocator, source, virtual_path);
    defer owner.deinit();
    const records = owner.legacyRepairRecords();
    const original_authority = MigrationParseAuthority{
        .ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
        .atoms = &owner.atoms,
        .scopes = &owner.parser.scopes,
        .type_store = &owner.parser.type_store,
    };

    var edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (edits.items) |edit| allocator.free(edit.replacement);
        edits.deinit(allocator);
    }
    var intents: std.ArrayListUnmanaged(RepairIntent) = .empty;
    var intents_owned = true;
    defer if (intents_owned) intents.deinit(allocator);
    var need_nominal_type = false;
    const need_match = records.matches.len > 0;
    const need_assert = records.asserts.len > 0;

    const nominal_type_alias = resolvedCoreAlias(original_authority, "Nominal", true) orelse "Nominal";
    const match_alias = resolvedCoreAlias(original_authority, "match", false) orelse "match";
    const assert_alias = resolvedCoreAlias(original_authority, "assert", false) orelse "assert";
    var descriptor: PatternDescriptor = .{ .alias = resolvedCoreAlias(original_authority, "P", false) orelse "P" };
    var next_callback_suffix: usize = 1;

    for (records.declarations) |declaration| {
        switch (declaration.kind) {
            .structural => {
                if (!std.mem.eql(u8, declaration.keyword_span.text(source), "structural")) continue;
                const replacement = try allocator.dupe(u8, "type");
                errdefer allocator.free(replacement);
                try edits.append(allocator, .{
                    .start = declaration.keyword_span.start,
                    .end = declaration.keyword_span.end,
                    .replacement = replacement,
                    .intent = .replace_legacy_declaration,
                });
                try intents.append(allocator, .replace_legacy_declaration);
            },
            .nominal => {
                if (!std.mem.eql(u8, declaration.keyword_span.text(source), "nominal")) continue;
                const body = switch (declaration.body) {
                    .present => |present| present.raw_span.text(source),
                    .absent => return error.UnsupportedRefactor,
                };
                const name = declaration.name_span.text(source);
                if (name.len == 0 or !isIdentStart(name[0])) return error.UnsupportedRefactor;
                const first = std.ascii.toLower(name[0]);
                const brand = try allocator.print("{c}{s}Brand", .{ first, name[1..] });
                defer allocator.free(brand);
                if (hasModuleParsedBinding(original_authority, brand)) return .refused;
                const export_prefix: []const u8 = if (declaration.export_span != null) "export " else "";
                const replacement = try allocator.print(
                    "declare const {s}: unique symbol;\n{s}type {s} = {s}<{s}, typeof {s}>;",
                    .{ brand, export_prefix, name, nominal_type_alias, body, brand },
                );
                errdefer allocator.free(replacement);
                try edits.append(allocator, .{
                    .start = declaration.full_span.start,
                    .end = declaration.full_span.end,
                    .replacement = replacement,
                    .intent = .replace_legacy_declaration,
                });
                try intents.append(allocator, .replace_legacy_declaration);
                need_nominal_type = true;
            },
        }
    }

    for (records.asserts) |record| {
        const replacement = try allocator.print("{s}({s});", .{
            assert_alias,
            record.predicate_span.text(source),
        });
        errdefer allocator.free(replacement);
        try edits.append(allocator, .{
            .start = record.full_span.start,
            .end = record.full_span.end,
            .replacement = replacement,
            .intent = .replace_legacy_assert,
        });
        try intents.append(allocator, .replace_legacy_assert);
    }

    for (records.matches, 0..) |record, record_index| {
        var nested = false;
        for (records.matches, 0..) |other, other_index| {
            if (record_index == other_index) continue;
            if (other.full_span.start <= record.full_span.start and
                record.full_span.end <= other.full_span.end)
            {
                nested = true;
                break;
            }
        }
        if (nested) continue;
        const replacement = try appendLegacyMatchReplacement(
            allocator,
            source,
            records.match_arms,
            record,
            match_alias,
            &descriptor,
            original_authority,
            &next_callback_suffix,
        );
        errdefer allocator.free(replacement);
        try edits.append(allocator, .{
            .start = record.full_span.start,
            .end = record.full_span.end,
            .replacement = replacement,
            .intent = .replace_legacy_match,
        });
        try intents.append(allocator, .replace_legacy_match);
    }

    if (edits.items.len == 0 and records.nominal_initializers.len == 0) {
        return .{ .no_forms = null };
    }
    if (edits.items.len > 0) {
        if (!try dependenciesAreNormalized(allocator, original_authority, virtual_path, import_reader, 0)) return .refused;
    }

    var prefix: std.ArrayListUnmanaged(u8) = .empty;
    defer prefix.deinit(allocator);
    if (need_nominal_type and resolvedCoreAlias(original_authority, "Nominal", true) == null) {
        if (hasModuleParsedBinding(original_authority, "Nominal")) return .refused;
        try prefix.appendSlice(allocator, "import type { Nominal } from \"zttp:core\";\n");
    }
    if (need_match or need_assert or descriptor.used) {
        var missing: std.ArrayListUnmanaged(u8) = .empty;
        defer missing.deinit(allocator);
        if (need_match and resolvedCoreAlias(original_authority, "match", false) == null) {
            if (hasModuleParsedBinding(original_authority, "match")) return .refused;
            try missing.appendSlice(allocator, "match");
        }
        if (need_assert and resolvedCoreAlias(original_authority, "assert", false) == null) {
            if (hasModuleParsedBinding(original_authority, "assert")) return .refused;
            if (missing.items.len > 0) try missing.appendSlice(allocator, ", ");
            try missing.appendSlice(allocator, "assert");
        }
        if (descriptor.used and resolvedCoreAlias(original_authority, "P", false) == null) {
            if (hasModuleParsedBinding(original_authority, "P")) return .refused;
            if (missing.items.len > 0) try missing.appendSlice(allocator, ", ");
            try missing.appendSlice(allocator, "P");
        }
        if (missing.items.len > 0) {
            try prefix.print(allocator, "import {{ {s} }} from \"zttp:core\";\n", .{missing.items});
        }
    }

    var migrated_buf: ?[]u8 = if (edits.items.len == 0)
        null
    else
        try applyLegacyBatchEdits(allocator, source, edits.items, prefix.items);
    defer if (migrated_buf) |buf| allocator.free(buf);
    const typed_source: []const u8 = migrated_buf orelse source;

    var typed_capture = TypedMigrationCapture{ .allocator = allocator, .source = typed_source };
    defer typed_capture.deinit();
    var migrated_check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, typed_source, virtual_path, .{
        .json_mode = true,
        .import_reader = import_reader,
        .sql_schema_path = sql_schema_path,
        .policy_source = policy_source,
        .analysis_observer = typed_capture.observer(),
    });
    var migrated_check_owned = true;
    defer if (migrated_check_owned) migrated_check.deinit(allocator);
    if (migrated_check.analyzer_error) |err| return err;

    if (edits.items.len == 0 and typed_capture.evidence.items.len == 0) {
        migrated_check_owned = false;
        return .{ .no_forms = migrated_check };
    }
    if (edits.items.len == 0) {
        if (!try dependenciesAreNormalized(allocator, original_authority, virtual_path, import_reader, 0)) return .refused;
    }

    var nominal_edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (nominal_edits.items) |edit| allocator.free(edit.replacement);
        nominal_edits.deinit(allocator);
    }
    const resolved_nominal_alias = resolvedCoreAlias(original_authority, "nominal", false);
    const nominal_alias = resolved_nominal_alias orelse "nominal";
    if (typed_capture.evidence.items.len > 0 and resolved_nominal_alias == null and
        hasModuleParsedBinding(original_authority, "nominal")) return .refused;
    for (typed_capture.evidence.items) |evidence| {
        const initializer = evidence.initializer_span.text(typed_source);
        if (initializer.len == 0) return .refused;
        const authored_target = evidence.annotation_span.text(typed_source);
        if (authored_target.len == 0) return .refused;
        const replacement = try allocator.print("{s}<{s}>({s})", .{ nominal_alias, authored_target, initializer });
        errdefer allocator.free(replacement);
        const edit = LegacyBatchEdit{
            .start = evidence.initializer_span.start,
            .end = evidence.initializer_span.end,
            .replacement = replacement,
            .intent = .wrap_implicit_nominal_initializer,
        };
        try nominal_edits.append(allocator, edit);
        try intents.append(allocator, .wrap_implicit_nominal_initializer);
    }
    if (intents.items.len == 0) {
        return .{ .no_forms = null };
    }
    var wrapped: ?[]u8 = null;
    defer if (wrapped) |value| allocator.free(value);
    if (nominal_edits.items.len > 0) {
        const nominal_prefix: []const u8 = if (resolved_nominal_alias == null)
            "import { nominal } from \"zttp:core\";\n"
        else
            "";
        wrapped = try applyLegacyBatchEdits(allocator, typed_source, nominal_edits.items, nominal_prefix);
    }
    const candidate = wrapped orelse migrated_buf orelse unreachable;

    var validation_capture = MigrationValidationCapture{
        .allocator = allocator,
        .original_source = source,
        .original_ir_view = original_authority.ir_view,
        .original_atoms = original_authority.atoms,
        .original_scopes = original_authority.scopes,
        .original_store = original_authority.type_store,
        .declarations = records.declarations,
        .asserts = records.asserts,
        .matches = records.matches,
        .match_arms = records.match_arms,
        .typed_source = typed_source,
        .typed_diagnostics = typed_capture.evidence.items,
        .candidate_source = candidate,
        .intents = intents.items,
    };
    var candidate_check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, candidate, virtual_path, .{
        .json_mode = true,
        .import_reader = import_reader,
        .sql_schema_path = sql_schema_path,
        .policy_source = policy_source,
        .analysis_observer = validation_capture.observer(),
    });
    var candidate_check_owned = true;
    defer if (candidate_check_owned) candidate_check.deinit(allocator);
    if (candidate_check.analyzer_error) |err| return err;
    const hard_errors = candidate_check.parse_errors + candidate_check.link_errors +
        candidate_check.type_errors + candidate_check.bool_errors;
    if (hard_errors > 0 or !validation_capture.observed or !validation_capture.validated) {
        return .refused;
    }
    candidate_check_owned = false;
    intents_owned = false;
    if (wrapped) |value| {
        wrapped = null;
        return .{ .migrated = .{ .source = value, .intents = intents, .check = candidate_check } };
    }
    const owned_migrated = migrated_buf.?;
    migrated_buf = null;
    return .{ .migrated = .{ .source = owned_migrated, .intents = intents, .check = candidate_check } };
}

pub fn normalizeSourceWithSchema(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    sql_schema_path: ?[]const u8,
) !NormalizeResult {
    return normalizeSourceWithOptions(allocator, source, virtual_path, .{
        .sql_schema_path = sql_schema_path,
    });
}

test "normalizeSource retains the SQL schema during legacy migration" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE users (id INTEGER NOT NULL, name TEXT NOT NULL);\n",
    });
    const schema_path = try tmp.dir.realPathFileAlloc(std.testing.io, "schema.sql", allocator);
    defer allocator.free(schema_path);
    const source =
        \\import { sql, sqlMany } from "zttp:sql";
        \\structural Guardrails<T> = Proof<T, "state_isolated">;
        \\sql("listUsers", "SELECT id, name FROM users ORDER BY id ASC");
        \\function handler(req: Request): Guardrails<Response> {
        \\  return Response.json({ users: sqlMany("listUsers") });
        \\}
    ;
    var result = try normalizeSourceWithSchema(allocator, source, "handler.ts", schema_path);
    defer result.deinit(allocator);
    try std.testing.expect(result.fully_canonical);
    try std.testing.expectEqual(@as(u32, 0), result.residual);
    try std.testing.expectEqual(@as(usize, 1), result.rewrite_trace.items.len);
    try std.testing.expectEqual(RepairIntent.replace_legacy_declaration, result.rewrite_trace.items[0]);
}

pub fn normalizeSourceWithOptions(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    options: NormalizeOptions,
) !NormalizeResult {
    const sql_schema_path = options.sql_schema_path;
    const policy_source = options.policy_source;
    var current = try allocator.dupe(u8, source);
    errdefer allocator.free(current);
    var trace: std.ArrayListUnmanaged(RepairIntent) = .empty;
    errdefer trace.deinit(allocator);

    var iterations: u32 = 0;
    var converged = false;
    var legacy_refused = false;
    var legacy_checked = false;
    var current_check: ?precompile.CheckResult = null;
    defer if (current_check) |*c| c.deinit(allocator);
    while (iterations < max_normalize_iterations) {
        const legacy_migration_validated = repairPolicy.isGradable(.replace_legacy_declaration) and
            repairPolicy.isGradable(.wrap_implicit_nominal_initializer) and
            repairPolicy.isGradable(.replace_legacy_match) and
            repairPolicy.isGradable(.replace_legacy_assert);
        if (!legacy_checked and legacy_migration_validated) {
            legacy_checked = true;
            const outcome = migrateLegacyBatch(allocator, current, virtual_path, options.import_reader, sql_schema_path, policy_source) catch |err| switch (err) {
                error.UnsupportedRefactor, error.OverlappingRepairs => LegacyMigrationOutcome.refused,
                else => return err,
            };
            switch (outcome) {
                .no_forms => |maybe_check| {
                    if (maybe_check) |checked| {
                        if (current_check) |*old| old.deinit(allocator);
                        current_check = checked;
                    }
                },
                .refused => legacy_refused = true,
                .migrated => |batch_value| {
                    var batch = batch_value;
                    errdefer batch.deinit(allocator);
                    for (batch.intents.items) |intent| try trace.append(allocator, intent);
                    allocator.free(current);
                    current = batch.source;
                    batch.intents.deinit(allocator);
                    if (current_check) |*old| old.deinit(allocator);
                    current_check = batch.check;
                    iterations += 1;
                    continue;
                },
            }
        }
        if (legacy_refused) {
            converged = true;
            break;
        }
        if (current_check == null) {
            current_check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, current, virtual_path, .{
                .sql_schema_path = sql_schema_path,
                .policy_source = policy_source,
                .json_mode = true,
                .import_reader = options.import_reader,
            });
            if (current_check.?.analyzer_error) |err| return err;
        }
        const check = &current_check.?;
        const cur_band = countBand(check.json_diagnostics.items);

        // Line-keyed single-line refactors take priority each pass; they are
        // the original Phase-1 rewriters and rely on `applyRefactors`' overlap
        // guard.
        var result = Result{ .file = virtual_path };
        defer result.deinit(allocator);
        try buildLineRepairs(allocator, current, check.json_diagnostics.items, &result);

        // Span-keyed multi-line / convention rewrites for this pass.
        var stmt_result = Result{ .file = "" };
        defer stmt_result.deinit(allocator);
        try buildSpanRepairs(allocator, current, check.json_diagnostics.items, &stmt_result);

        const line_repairs = try selectValidated(
            allocator,
            current,
            result.repairs.items,
            virtual_path,
            sql_schema_path,
            policy_source,
            options.import_reader,
        );
        defer allocator.free(line_repairs);
        const span_repairs = try selectValidated(
            allocator,
            current,
            stmt_result.repairs.items,
            virtual_path,
            sql_schema_path,
            policy_source,
            options.import_reader,
        );
        defer allocator.free(span_repairs);

        if (line_repairs.len == 0 and span_repairs.len == 0) {
            converged = true;
            break;
        }

        const Step = struct { next: []u8, intents: []const RepairIntent, intents_owned: bool };
        const step: ?Step = blk: {
            if (line_repairs.len > 0) {
                const next = applyRepairs(allocator, current, line_repairs) catch |err| switch (err) {
                    // A pass we cannot apply deterministically (two repairs
                    // whose spans overlap, a stale snapshot, a span outside the
                    // source) stops the loop short of a fixed point rather than
                    // guessing.
                    error.OverlappingRepairs,
                    error.StaleRepair,
                    error.RepairOutOfBounds,
                    => break :blk null,
                    else => return err,
                };
                const intents = try allocator.alloc(RepairIntent, line_repairs.len);
                for (line_repairs, 0..) |repair, index| intents[index] = repair.intent;
                break :blk .{ .next = next, .intents = intents, .intents_owned = true };
            }
            // No line-derived repairs this pass: apply the innermost
            // non-overlapping subset of span repairs, post-order.
            const subset = selectNonOverlapping(allocator, span_repairs) catch |err| return err;
            defer allocator.free(subset);
            if (subset.len == 0) break :blk null;
            const next = applyRepairs(allocator, current, subset) catch |err| switch (err) {
                error.OverlappingRepairs,
                error.StaleRepair,
                error.RepairOutOfBounds,
                => break :blk null,
                else => return err,
            };
            const intents = try allocator.alloc(RepairIntent, subset.len);
            for (subset, 0..) |rw, i| intents[i] = rw.intent;
            break :blk .{ .next = next, .intents = intents, .intents_owned = true };
        };
        const s = step orelse break;
        const next = s.next;

        // Per-pass gate. Reject a rewrite that fails to parse/type-check (a
        // malformed replacement) or that does not strictly reduce the
        // canonical-band measure (no progress -> would loop to the cap).
        // Spec-discharge / flow diagnostics that a *fixed* strict error
        // unmasks are deliberately ignored: they are latent properties of the
        // handler, not introduced by the rewrite, and removing the masking
        // strict error is exactly the canonicalization we want.
        var next_check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, next, virtual_path, .{
            .sql_schema_path = sql_schema_path,
            .policy_source = policy_source,
            .json_mode = true,
            .import_reader = options.import_reader,
        });
        var next_check_owned = true;
        defer if (next_check_owned) next_check.deinit(allocator);
        if (next_check.analyzer_error) |err| {
            allocator.free(next);
            if (s.intents_owned) allocator.free(s.intents);
            return err;
        }
        const hard_errors = next_check.parse_errors + next_check.link_errors + next_check.type_errors + next_check.bool_errors;
        const next_band = countBand(next_check.json_diagnostics.items);
        const parse_fixed = check.parse_errors > 0 and hard_errors == 0;
        if (hard_errors > 0 or (!parse_fixed and next_band >= cur_band)) {
            allocator.free(next);
            if (s.intents_owned) allocator.free(s.intents);
            break;
        }

        // Record the applied intents. On an OOM here, free the freshly-built
        // `next` and any owned `intents` before propagating so the only live
        // allocations remain `current` and `trace` (both covered by errdefer).
        {
            errdefer allocator.free(next);
            errdefer if (s.intents_owned) allocator.free(s.intents);
            for (s.intents) |intent| try trace.append(allocator, intent);
        }
        if (s.intents_owned) allocator.free(s.intents);
        allocator.free(current);
        current = next;
        if (current_check) |*old| old.deinit(allocator);
        current_check = next_check;
        next_check_owned = false;
        iterations += 1;
    }

    // The layout pass runs last, over the rewrite fixed point, so a rewrite
    // never has to produce canonical whitespace and the printer never has to
    // understand a half-applied rewrite. It fails closed: a construct outside
    // its coverage leaves the rewritten bytes exactly as they are.
    var refusal: ?zts.printer.Refusal = null;
    var printed = false;
    if (options.layout and !legacy_refused) {
        var printer_refusal: zts.printer.Refusal = undefined;
        if (zts.printer.print(allocator, current, .{
            .reason_out = &printer_refusal,
        })) |formatted| {
            const layout_changed = !std.mem.eql(u8, current, formatted);
            allocator.free(current);
            current = formatted;
            printed = true;
            if (layout_changed) {
                if (current_check) |*old| old.deinit(allocator);
                current_check = null;
            }
        } else |err| switch (err) {
            error.UnprintableConstruct => refusal = printer_refusal,
            error.OutOfMemory => return err,
        }
    }

    // Collected over `current`, which is what this call emits: the canonical
    // source on stdout, or the bytes `--write` puts on disk. So a residual
    // diagnostic's line and column index the canonical source and not the file
    // as it stands before the run, even though `file` names that path. The
    // alternative - measuring the input - would report diagnostics the rewrite
    // loop has already cleared.
    var residual_diagnostics: std.ArrayListUnmanaged(ResidualDiagnostic) = if (legacy_refused)
        .empty
    else if (current_check) |*checked|
        try collectCanonicalResidualDiagnosticsFromCheck(allocator, checked)
    else
        try collectCanonicalResidualDiagnostics(
            allocator,
            current,
            virtual_path,
            sql_schema_path,
            policy_source,
            options.import_reader,
        );
    errdefer {
        for (residual_diagnostics.items) |*diag| diag.deinit(allocator);
        residual_diagnostics.deinit(allocator);
    }
    if (legacy_refused) {
        var refusal_diagnostic = ResidualDiagnostic{
            .code = try allocator.dupe(u8, "ZTS001"),
            .severity = &.{},
            .message = &.{},
            .file = &.{},
            .line = 1,
            .column = 1,
            .suggestion = null,
            .repair_intent = null,
            .reason = "the migration context was unresolved, unsupported, or unsafe",
        };
        errdefer refusal_diagnostic.deinit(allocator);
        refusal_diagnostic.severity = try allocator.dupe(u8, "error");
        refusal_diagnostic.message = try allocator.dupe(u8, "legacy syntax migration was refused");
        refusal_diagnostic.file = try allocator.dupe(u8, virtual_path);
        try residual_diagnostics.append(allocator, refusal_diagnostic);
    }
    var residual: u32 = 0;
    for (residual_diagnostics.items) |diag| {
        if (std.mem.eql(u8, diag.severity, "error")) residual += 1;
    }
    return .{
        .canonical_source = current,
        .rewrite_trace = trace,
        .converged = converged,
        .fully_canonical = residual == 0,
        .iterations = iterations,
        .residual = residual,
        .residual_diagnostics = residual_diagnostics,
        .printed = printed,
        // No refusal to report when the formatter was never asked to run or
        // skipped because legacy migration was refused.
        .printer_refusal = if (printed or !options.layout) null else refusal,
        .changed = !std.mem.eql(u8, source, current),
    };
}

/// Count the canonical-band diagnostics in a diagnostic set, at every
/// severity. This is the normalize loop's progress measure and not its verdict:
/// a pass that turns an advisory into its idiomatic spelling has made progress,
/// and a measure blind to advisories would read that pass as a stall and stop
/// the loop. The verdict - `fully_canonical` - counts errors only.
fn countBand(diagnostics: []const precompile.json_diag.JsonDiagnostic) u32 {
    var n: u32 = 0;
    for (diagnostics) |diag| {
        if (isCanonicalBandCode(diag.code)) n += 1;
    }
    return n;
}

/// Collect canonical-band diagnostics remaining in `source`.
fn collectCanonicalResidualDiagnostics(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    sql_schema_path: ?[]const u8,
    policy_source: ?[]const u8,
    import_reader: ?precompile_imports.ImportReader,
) !std.ArrayListUnmanaged(ResidualDiagnostic) {
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, source, virtual_path, .{
        .sql_schema_path = sql_schema_path,
        .policy_source = policy_source,
        .json_mode = true,
        .import_reader = import_reader,
    });
    defer check.deinit(allocator);

    if (check.analyzer_error) |err| return err;
    return collectCanonicalResidualDiagnosticsFromCheck(allocator, &check);
}

fn collectCanonicalResidualDiagnosticsFromCheck(
    allocator: std.mem.Allocator,
    check: *const precompile.CheckResult,
) !std.ArrayListUnmanaged(ResidualDiagnostic) {
    var out: std.ArrayListUnmanaged(ResidualDiagnostic) = .empty;
    errdefer {
        for (out.items) |*diag| diag.deinit(allocator);
        out.deinit(allocator);
    }
    for (check.json_diagnostics.items) |diag| {
        if (!isCanonicalBandCode(diag.code)) continue;
        var owned = try cloneResidualDiagnostic(allocator, diag);
        errdefer owned.deinit(allocator);
        try out.append(allocator, owned);
    }
    return out;
}

fn cloneResidualDiagnostic(
    allocator: std.mem.Allocator,
    diag: precompile.json_diag.JsonDiagnostic,
) !ResidualDiagnostic {
    const rule = zts.PolicyCatalog.findByCode(diag.code);
    var out = ResidualDiagnostic{
        .code = try allocator.dupe(u8, diag.code),
        .severity = &.{},
        .message = &.{},
        .file = &.{},
        .line = diag.line,
        .column = diag.column,
        .suggestion = null,
        .repair_intent = if (rule) |r| if (r.repair) |intent| intent.asString() else null else null,
        .reason = "no behavior-preserving normalizer rewrite applied",
    };
    errdefer out.deinit(allocator);
    out.severity = try allocator.dupe(u8, diag.severity);
    out.message = try allocator.dupe(u8, diag.message);
    out.file = try allocator.dupe(u8, diag.file);
    if (diag.suggestion) |s| out.suggestion = try allocator.dupe(u8, s);
    return out;
}

pub fn writeNormalizeJson(
    writer: anytype,
    file: []const u8,
    nr: *const NormalizeResult,
    written: bool,
) !void {
    const hash = zts.policyHash();
    try writer.writeAll("{\"ok\":true,\"file\":");
    try writeJsonString(writer, file);
    try writer.writeAll(",\"policy_hash\":");
    try writeJsonString(writer, &hash);
    try writer.print(
        ",\"converged\":{},\"fullyCanonical\":{},\"iterations\":{d},\"residual\":{d},\"written\":{}",
        .{ nr.converged, nr.fully_canonical, nr.iterations, nr.residual, written },
    );
    try writer.writeAll(",\"rewriteTrace\":[");
    for (nr.rewrite_trace.items, 0..) |intent, i| {
        if (i > 0) try writer.writeByte(',');
        try writeJsonString(writer, intent.asString());
    }
    try writer.writeAll("],\"residualDiagnostics\":[");
    for (nr.residual_diagnostics.items, 0..) |*diag, i| {
        if (i > 0) try writer.writeByte(',');
        try writeResidualDiagnosticJson(writer, diag);
    }
    try writer.writeAll("],\"canonicalSource\":");
    try writeJsonString(writer, nr.canonical_source);
    try writer.writeAll("}\n");
}

fn writeResidualDiagnosticJson(writer: anytype, diag: *const ResidualDiagnostic) !void {
    try writer.writeAll("{\"code\":");
    try writeJsonString(writer, diag.code);
    try writer.writeAll(",\"severity\":");
    try writeJsonString(writer, diag.severity);
    try writer.writeAll(",\"message\":");
    try writeJsonString(writer, diag.message);
    try writer.writeAll(",\"file\":");
    try writeJsonString(writer, diag.file);
    try writer.print(",\"line\":{d},\"column\":{d}", .{ diag.line, diag.column });
    try writer.writeAll(",\"suggestion\":");
    if (diag.suggestion) |s| {
        try writeJsonString(writer, s);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"repairIntent\":");
    if (diag.repair_intent) |intent| {
        try writeJsonString(writer, intent);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"reason\":");
    try writeJsonString(writer, diag.reason);
    try writer.writeByte('}');
}

/// `zts normalize <file> [--write] [--check] [--json]` — the gofmt-for-
/// semantics surface. Default prints canonical source; `--write` rewrites in
/// place (refusing unless fully canonical); `--check` exits 1 when not yet
/// canonical (CI gate); `--json` emits a structured envelope with the rewrite
/// trace. Reachable as both `zts normalize` and `zttp normalize`.
pub fn runNormalizeWithArgs(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var file: ?[]const u8 = null;
    var write_mode = false;
    var check_mode = false;
    var json_mode = false;
    var sql_schema_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--write")) {
            write_mode = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_mode = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--sql-schema")) {
            i += 1;
            if (i >= argv.len) return error.InvalidArgument;
            sql_schema_path = argv[i];
        } else if (std.mem.eql(u8, arg, "--help")) {
            try printNormalizeHelp();
            return;
        } else if (!std.mem.startsWith(u8, arg, "-") and file == null) {
            file = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    const path = file orelse {
        const usage = "Usage: zts normalize <file> [--write] [--check] [--json] [--sql-schema <path>]\n";
        writeAllFd(std.c.STDERR_FILENO, usage) catch {};
        std.process.exit(1);
    };
    if (write_mode and check_mode) return error.InvalidArgument;

    var nr = try normalizeWithSchema(allocator, path, sql_schema_path);
    defer nr.deinit(allocator);

    const written = write_mode and nr.fully_canonical and nr.converged and nr.printed;
    if (written) try zts.file_io.writeFile(allocator, path, nr.canonical_source);

    if (json_mode) {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        // `written` is the machine channel's answer to "is the file on disk
        // canonical now", so it has to agree with every condition the write
        // path checks - the formatter refusal included. It reported true for a
        // file the refusal then declined to write.
        try writeNormalizeJson(
            &aw.writer,
            path,
            &nr,
            written,
        );
        if (aw.written().len > 0) try writeAllFd(std.c.STDOUT_FILENO, aw.written());
    }

    if (!nr.printed) reportPrinterRefusal(path, nr.printer_refusal);

    if (check_mode) {
        // gofmt -l semantics: the file is "clean" only if it is ALREADY in
        // canonical form, i.e. normalize changed nothing and no canonical-band
        // diagnostic remains. The measure is the bytes, not the pass count: a
        // file no rewrite fires on can still be laid out differently, and an
        // iteration count cannot see that.
        //
        // A file the formatter refused is not canonical either, and reporting
        // it clean made the CI gate green over every file that was never laid
        // out - it is `--write`'s exit 1 and `--check`'s exit 0 disagreeing
        // about one file. A refusal leaves the bytes untouched, so `changed`
        // is false and cannot carry this on its own.
        if (nr.changed or !nr.fully_canonical or !nr.printed) {
            if (!json_mode) {
                writeAllFd(std.c.STDERR_FILENO, path) catch {};
                writeAllFd(std.c.STDERR_FILENO, "\n") catch {};
            }
            std.process.exit(1);
        }
        return;
    }

    if (write_mode) {
        // Never silently accept a partial normalization: refuse the write when
        // the loop did not reach a fixed point or a canonical-band diagnostic
        // remains (an unrewritten construct from a not-yet-implemented phase).
        if (!nr.converged or !nr.fully_canonical) {
            if (!json_mode) {
                const msg = "normalize: not fully canonical; refusing --write (run `zts check` for residual)\n";
                writeAllFd(std.c.STDERR_FILENO, msg) catch {};
            }
            std.process.exit(1);
        }
        // A file the formatter refused would be written in the author's
        // layout under a name that claims canonical form. Decline instead.
        if (!nr.printed) {
            if (!json_mode) {
                const msg = "normalize: the canonical formatter refused this file; refusing --write\n";
                writeAllFd(std.c.STDERR_FILENO, msg) catch {};
            }
            std.process.exit(1);
        }
        return;
    }

    if (!json_mode and nr.canonical_source.len > 0) {
        try writeAllFd(std.c.STDOUT_FILENO, nr.canonical_source);
    }
}

/// Name the construct on stderr. A refusal that printed nothing would be read
/// as coverage, and the gate over the corpus is what widens the printer.
fn reportPrinterRefusal(path: []const u8, reason: ?zts.printer.Refusal) void {
    const head = "normalize: printer refused ";
    writeAllFd(std.c.STDERR_FILENO, head) catch {};
    writeAllFd(std.c.STDERR_FILENO, path) catch {};
    const text = if (reason) |r| r.text() else "unknown";
    writeAllFd(std.c.STDERR_FILENO, ": ") catch {};
    writeAllFd(std.c.STDERR_FILENO, text) catch {};
    writeAllFd(std.c.STDERR_FILENO, "\n") catch {};
}

fn printNormalizeHelp() !void {
    const help =
        \\zts normalize - rewrite a handler into Canonical Normal Form
        \\
        \\Usage: zts normalize <file> [--write] [--check] [--json] [--sql-schema <path>]
        \\
        \\  (default)      print the canonical source to stdout
        \\  --write        rewrite the file in place (refuses unless fully canonical)
        \\  --check        exit 1 if the file is not already canonical (CI gate)
        \\  --json         emit a structured envelope with the rewrite trace
        \\  --sql-schema   schema a `zttp:sql` handler is type-checked against
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

pub fn writeJson(writer: anytype, result: *const Result) !void {
    try writeJsonWithSimulation(writer, result, null);
}

pub fn writeJsonWithSimulation(
    writer: anytype,
    result: *const Result,
    simulation: ?SimulationSummary,
) !void {
    const hash = zts.policyHash();
    try writer.writeAll("{\"ok\":true,\"file\":");
    try writeJsonString(writer, result.file);
    try writer.writeAll(",\"policy_hash\":");
    try writeJsonString(writer, &hash);
    try writer.writeAll(",\"refactors\":[");
    for (result.repairs.items, 0..) |r, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"kind\":");
        try writeJsonString(writer, @tagName(r.intent));
        try writer.print(",\"line\":{d},\"column\":{d},\"message\":", .{ r.line, r.column });
        try writeJsonString(writer, r.message);
        try writer.writeAll(",\"replacement\":");
        try writeJsonString(writer, r.replacement);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
    if (simulation) |sim| {
        try writer.print(
            ",\"simulation\":{{\"ok\":{},\"total\":{d},\"new\":{d},\"preexisting\":{d}}}",
            .{ sim.ok, sim.total, sim.new_count, sim.preexisting_count },
        );
    }
    try writer.writeAll("}\n");
}

pub fn runWithArgs(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var file: ?[]const u8 = null;
    var json_mode = false;
    var simulate_mode = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "--simulate")) {
            simulate_mode = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try printHelp();
            return;
        } else if (!std.mem.startsWith(u8, arg, "-") and file == null) {
            file = arg;
        } else {
            return error.InvalidArgument;
        }
    }
    const path = file orelse {
        const usage = "Usage: zts canonicalize <file> --json [--simulate]\n";
        writeAllFd(std.c.STDERR_FILENO, usage) catch {};
        std.process.exit(1);
    };
    if (!json_mode) return error.InvalidArgument;

    var result = try collect(allocator, path);
    defer result.deinit(allocator);
    const simulation = if (simulate_mode)
        try simulateRepairs(allocator, path, &result)
    else
        null;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeJsonWithSimulation(&aw.writer, &result, simulation);
    if (aw.written().len > 0) try writeAllFd(std.c.STDOUT_FILENO, aw.written());
}

fn printHelp() !void {
    const help =
        \\zts canonicalize - preview canonical local refactors
        \\
        \\Usage: zts canonicalize <file> --json [--simulate]
        \\
        \\Emits rewrite intents only. --simulate applies previews in memory and
        \\runs the edit simulation; it never writes source.
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

test "canonicalFunctionReplacement rewrites arrow expression" {
    const got = try canonicalFunctionReplacement(std.testing.allocator, "const parse = (x: number): number => x;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("function parse(x: number): number { return x; }", got);
}

test "canonicalFunctionReplacement rewrites exported arrow expression" {
    const got = try canonicalFunctionReplacement(std.testing.allocator, "export const load = (id: string): Response => Response.text(id);");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("export function load(id: string): Response { return Response.text(id); }", got);
}

test "canonicalFunctionReplacement wraps single arrow param" {
    const got = try canonicalFunctionReplacement(std.testing.allocator, "const id = x => x;");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("function id(x) { return x; }", got);
}

test "canonicalFunctionReplacement rejects typed const bindings" {
    try std.testing.expectError(
        error.UnsupportedRefactor,
        canonicalFunctionReplacement(std.testing.allocator, "const parse: Parser = (x: number): number => x;"),
    );
}

test "canonicalFunctionReplacement rejects generic arrow helpers" {
    try std.testing.expectError(
        error.UnsupportedRefactor,
        canonicalFunctionReplacement(std.testing.allocator, "const id = <T>(x: T): T => x;"),
    );
}

test "avoidableLetReplacement rewrites local let" {
    const got = try avoidableLetReplacement(std.testing.allocator, "    let key = \"API_KEY\";");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("    const key = \"API_KEY\";", got);
}

test "avoidableLetReplacement rewrites for-of binding" {
    const got = try avoidableLetReplacement(std.testing.allocator, "for (let item of items) {");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("for (const item of items) {", got);
}

test "redundantBoolCompareReplacement rewrites `=== true` to bare boolean" {
    // `  const ok = ready === true;` -- `===` operator starts at column 20.
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  const ok = ready === true;", 20, true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  const ok = ready;", got);
}

test "redundantBoolCompareReplacement rewrites `=== false` to negation" {
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  const ok = ready === false;", 20, false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  const ok = !ready;", got);
}

test "redundantBoolCompareReplacement rewrites `!== false` to bare boolean" {
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  const ok = ready !== false;", 20, true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  const ok = ready;", got);
}

test "redundantBoolCompareReplacement rewrites literal-on-left form" {
    // `  if (true === ready) { ... }` -- `===` operator starts at column 12.
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  if (true === ready) { return Response.text(\"a\"); }", 12, true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  if (ready) { return Response.text(\"a\"); }", got);
}

test "redundantBoolCompareReplacement preserves trailing line content for `if`" {
    // `  if (ready === true) { ... }` -- `===` operator starts at column 13.
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  if (ready === true) { return Response.text(\"a\"); }", 13, true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  if (ready) { return Response.text(\"a\"); }", got);
}

test "redundantBoolCompareReplacement keeps member-access value operand" {
    // `  const ok = req.ready === true;` -- `===` operator starts at column 24.
    const got = try redundantBoolCompareReplacement(std.testing.allocator, "  const ok = req.ready === true;", 24, true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("  const ok = req.ready;", got);
}

test "redundantBoolCompareReplacement refuses a non-simple value operand" {
    // A call-valued operand (`ready()`) cannot be re-spelled as a bare boolean
    // without re-deriving its span and risking a behavior change: refuse it.
    // `  const ok = ready() === true;` -- `===` operator starts at column 22.
    try std.testing.expectError(
        error.UnsupportedRefactor,
        redundantBoolCompareReplacement(std.testing.allocator, "  const ok = ready() === true;", 22, true),
    );
}

fn expectCanonicalizeEnvelope(json: []const u8, file: []const u8, expected_count: usize) !std.json.Parsed(std.json.Value) {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    errdefer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const obj = parsed.value.object;
    const ok = obj.get("ok") orelse return error.MissingOk;
    const file_value = obj.get("file") orelse return error.MissingFile;
    const hash = obj.get("policy_hash") orelse return error.MissingPolicyHash;
    const refactors = obj.get("refactors") orelse return error.MissingRefactors;
    try std.testing.expect(ok == .bool and ok.bool);
    try std.testing.expect(file_value == .string);
    try std.testing.expectEqualStrings(file, file_value.string);
    try std.testing.expect(hash == .string);
    try std.testing.expectEqual(@as(usize, 64), hash.string.len);
    try std.testing.expect(refactors == .array);
    try std.testing.expectEqual(expected_count, refactors.array.items.len);
    for (refactors.array.items) |item| {
        try std.testing.expect(item == .object);
        const refactor = item.object;
        try std.testing.expect((refactor.get("kind") orelse return error.MissingKind) == .string);
        try std.testing.expect((refactor.get("line") orelse return error.MissingLine) == .integer);
        try std.testing.expect((refactor.get("column") orelse return error.MissingColumn) == .integer);
        try std.testing.expect((refactor.get("message") orelse return error.MissingMessage) == .string);
        try std.testing.expect((refactor.get("replacement") orelse return error.MissingReplacement) == .string);
    }
    return parsed;
}

fn collectAndWriteJson(source: []const u8) !struct { json: []u8, file: []const u8 } {
    const virtual_path = "handler.ts";
    var preview = try collectFromSource(std.testing.allocator, source, virtual_path);
    defer preview.deinit(std.testing.allocator);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeJson(&aw.writer, &preview);

    const json = try aw.toOwnedSlice();
    errdefer std.testing.allocator.free(json);
    // Dupe so callers can keep their `defer free(out.file)` symmetry.
    const file = try std.testing.allocator.dupe(u8, virtual_path);
    return .{ .json = json, .file = file };
}

test "repair APIs refuse an analyzer failure" {
    const source =
        \\const value: `` = "x";
        \\function handler(req: Request): Response { return Response.text("ok"); }
    ;
    try std.testing.expectError(error.UnresolvedTypeBinding, collectFromSource(std.testing.allocator, source, "handler.ts"));
    try std.testing.expectError(error.UnresolvedTypeBinding, normalizeSource(std.testing.allocator, source, "handler.ts"));
}

test "writeJson envelope is stable with no refactors" {
    const source =
        \\function handler(req: Request): Response {
        \\  return Response.json({ ok: true });
        \\}
    ;
    const out = try collectAndWriteJson(source);
    defer std.testing.allocator.free(out.json);
    defer std.testing.allocator.free(out.file);

    var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 0);
    defer parsed.deinit();
}

test "canonicalize json prints the tag name of each repair intent" {
    const cases = [_]struct { intent: RepairIntent, kind: []const u8 }{
        .{ .intent = .replace_arrow_with_function, .kind = "replace_arrow_with_function" },
        .{ .intent = .replace_export_arrow_with_function, .kind = "replace_export_arrow_with_function" },
        .{ .intent = .replace_let_with_const, .kind = "replace_let_with_const" },
        .{ .intent = .replace_compound_assign_with_explicit, .kind = "replace_compound_assign_with_explicit" },
        .{ .intent = .drop_redundant_bool_compare, .kind = "drop_redundant_bool_compare" },
        .{ .intent = .canonicalize_for_of_const, .kind = "canonicalize_for_of_const" },
        .{ .intent = .canonicalize_capability_key_alias, .kind = "canonicalize_capability_key_alias" },
        .{ .intent = .replace_chained_ternary_with_match, .kind = "replace_chained_ternary_with_match" },
    };
    for (cases) |case| {
        var result = Result{ .file = "handler.ts" };
        defer result.repairs.deinit(std.testing.allocator);
        try result.repairs.append(std.testing.allocator, .{
            .intent = case.intent,
            .line = 1,
            .column = 1,
            .replacement = "r",
            .original = "o",
        });

        var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer aw.deinit();
        try writeJson(&aw.writer, &result);

        var parsed = try expectCanonicalizeEnvelope(aw.written(), "handler.ts", 1);
        defer parsed.deinit();
        const refactor = parsed.value.object.get("refactors").?.array.items[0].object;
        try std.testing.expectEqualStrings(case.kind, refactor.get("kind").?.string);
    }
}

test "every graded rewrite this rewriter emits discharges against its law" {
    // The differential check, and the reason the validator lives in `zts` with
    // its own scanners rather than calling back into this file. Two independent
    // derivations of the same law run over the same real input: this rewriter
    // produces the edit, and `repair_validator` re-derives what the edit should
    // have been and compares byte for byte. Agreeing proves both; a unit test
    // on either alone proves only that it agrees with itself.
    //
    // Driven off `rewrite_row_intents`, so a row that becomes gradable without
    // a fixture here fails the coverage assertion at the end rather than
    // slipping through untested.
    const allocator = std.testing.allocator;
    const fixtures = [_]struct { intent: RepairIntent, source: []const u8 }{
        .{ .intent = .replace_let_with_const, .source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
        },
        .{ .intent = .canonicalize_for_of_const, .source =
        \\function handler(req: Request): Response {
        \\  const items = [1, 2];
        \\  for (let item of items) {
        \\    Response.json({ item: item });
        \\  }
        \\  return Response.json({ ok: true });
        \\}
        },
        .{ .intent = .replace_compound_assign_with_explicit, .source =
        \\function handler(req: Request): Response {
        \\  let total = 10;
        \\  total -= 2 + 3;
        \\  return Response.json({ total: total });
        \\}
        },
        .{ .intent = .replace_arrow_with_function, .source =
        \\const parse = (x: number): number => x;
        \\function handler(req: Request): Response {
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({ a: a, b: b });
        \\}
        },
        .{ .intent = .replace_export_arrow_with_function, .source =
        \\export const load = (id: string): Response => Response.text(id);
        \\function handler(req: Request): Response {
        \\  return load("x");
        \\}
        },
        .{ .intent = .drop_redundant_bool_compare, .source =
        \\function handler(req: Request): Response {
        \\  const ready = true;
        \\  if (ready === true) { return Response.json({ ok: true }); }
        \\  return Response.json({ ok: false });
        \\}
        },
    };

    var checked: usize = 0;
    for (fixtures) |fixture| {
        if (!repairPolicy.isGradable(fixture.intent)) continue;

        // Both builders, not just the line-keyed one. `collectFromSource` runs
        // `buildLineRepairs` alone, so driving this test off it would have left
        // every span-keyed rewrite - which is every multi-line one - collecting
        // nothing and reporting a pass over the rows it did reach.
        var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, fixture.source, "handler.ts", .{
            .json_mode = true,
        });
        defer check.deinit(allocator);
        var result = Result{ .file = "handler.ts" };
        defer result.deinit(allocator);
        try buildLineRepairs(allocator, fixture.source, check.json_diagnostics.items, &result);
        try buildSpanRepairs(allocator, fixture.source, check.json_diagnostics.items, &result);

        var found: ?Repair = null;
        for (result.repairs.items) |r| {
            if (r.intent == fixture.intent) {
                found = r;
                break;
            }
        }
        const refactor = found orelse {
            std.debug.print("no {s} refactor emitted for its fixture\n", .{@tagName(fixture.intent)});
            return error.TestFailed;
        };

        var one = [_]Repair{refactor};
        const repaired = try applyRepairs(allocator, fixture.source, &one);
        defer allocator.free(repaired);

        switch (try repairPolicy.validateApplication(
            allocator,
            fixture.intent,
            fixture.source,
            repaired,
            refactor.line,
        )) {
            .equivalent => checked += 1,
            .not_law_shape => |why| {
                std.debug.print("{s}: the rewriter and its law disagree: {s}\n", .{ @tagName(fixture.intent), why });
                return error.TestFailed;
            },
            .no_validator => {
                std.debug.print("{s} is gradable and has no validator\n", .{@tagName(fixture.intent)});
                return error.TestFailed;
            },
            .undecided => |why| {
                std.debug.print("{s}: its validator formed no answer: {s}\n", .{ @tagName(fixture.intent), why });
                return error.TestFailed;
            },
        }
    }

    // Every gradable row this rewriter can emit is covered above. A new one
    // fails here rather than shipping a graded intent nothing cross-checks.
    var gradable_rows: usize = 0;
    for (rewrite_row_intents) |intent| {
        if (repairPolicy.isGradable(intent)) gradable_rows += 1;
    }
    try std.testing.expectEqual(gradable_rows, checked);
}

test "writeJson envelope covers all deterministic refactor kinds" {
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
        kind: []const u8,
        replacement: []const u8,
    }{
        .{
            .name = "reused arrow helper",
            .source =
            \\const parse = (x: number): number => x;
            \\function handler(req: Request): Response {
            \\  const a = parse(1);
            \\  const b = parse(2);
            \\  return Response.json({ a: a, b: b });
            \\}
            ,
            .kind = "replace_arrow_with_function",
            .replacement = "function parse(x: number): number { return x; }",
        },
        .{
            .name = "exported function const",
            .source =
            \\export const load = (id: string): Response => Response.text(id);
            \\function handler(req: Request): Response {
            \\  return load("x");
            \\}
            ,
            .kind = "replace_export_arrow_with_function",
            .replacement = "export function load(id: string): Response { return Response.text(id); }",
        },
        .{
            .name = "avoidable let",
            .source =
            \\function handler(req: Request): Response {
            \\  let count = 1;
            \\  return Response.json({ count: count });
            \\}
            ,
            .kind = "replace_let_with_const",
            .replacement = "  const count = 1;",
        },
        .{
            .name = "for-of let",
            .source =
            \\function handler(req: Request): Response {
            \\  const items = [1, 2];
            \\  for (let item of items) {
            \\    Response.json({ item: item });
            \\  }
            \\  return Response.json({ ok: true });
            \\}
            ,
            .kind = "canonicalize_for_of_const",
            .replacement = "  for (const item of items) {",
        },
        .{
            .name = "capability alias",
            .source =
            \\import { env } from "zttp:env";
            \\function handler(req: Request): Response {
            \\  let key = "API_KEY";
            \\  const value = env(key);
            \\  return Response.json({ value: value });
            \\}
            ,
            .kind = "canonicalize_capability_key_alias",
            .replacement = "  const key = \"API_KEY\";",
        },
    };

    for (cases) |case| {
        const out = try collectAndWriteJson(case.source);
        defer std.testing.allocator.free(out.json);
        defer std.testing.allocator.free(out.file);

        var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 1);
        defer parsed.deinit();
        const refactor = parsed.value.object.get("refactors").?.array.items[0].object;
        try std.testing.expectEqualStrings(case.kind, refactor.get("kind").?.string);
        try std.testing.expectEqualStrings(case.replacement, refactor.get("replacement").?.string);
        _ = case.name;
    }
}

test "unsupported typed function-valued const is skipped, not fatal" {
    const source =
        \\structural Loader = (id: string) => Response;
        \\export const load: Loader = (id: string): Response => Response.text(id);
        \\function handler(req: Request): Response {
        \\  return load("x");
        \\}
    ;
    const out = try collectAndWriteJson(source);
    defer std.testing.allocator.free(out.json);
    defer std.testing.allocator.free(out.file);

    var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 0);
    defer parsed.deinit();
}

test "generic arrow helper preview is skipped, not malformed" {
    const source =
        \\const id = <T>(x: T): T => x;
        \\function handler(req: Request): Response {
        \\  const a = id(1);
        \\  const b = id(2);
        \\  return Response.json({ a: a, b: b });
        \\}
    ;
    const out = try collectAndWriteJson(source);
    defer std.testing.allocator.free(out.json);
    defer std.testing.allocator.free(out.file);

    var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 0);
    defer parsed.deinit();
}

test "dynamic literal-prefix capability alias is not treated as static" {
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  let key = ["API_", req.headers["x"]].join("");
        \\  const value = env(key);
        \\  return Response.json({ value: value });
        \\}
    ;
    const out = try collectAndWriteJson(source);
    defer std.testing.allocator.free(out.json);
    defer std.testing.allocator.free(out.file);

    var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 1);
    defer parsed.deinit();
    const refactor = parsed.value.object.get("refactors").?.array.items[0].object;
    try std.testing.expectEqualStrings("replace_let_with_const", refactor.get("kind").?.string);
}

test "capability alias preview stays in enclosing scope" {
    const source =
        \\import { env } from "zttp:env";
        \\function other(req: Request): Response {
        \\  let key = "API_KEY";
        \\  return Response.text(key);
        \\}
        \\function handler(req: Request): Response {
        \\  let key = req.headers["x"];
        \\  const value = env(key);
        \\  return Response.json({ value: value });
        \\}
    ;
    const out = try collectAndWriteJson(source);
    defer std.testing.allocator.free(out.json);
    defer std.testing.allocator.free(out.file);

    var parsed = try expectCanonicalizeEnvelope(out.json, out.file, 2);
    defer parsed.deinit();
    const refactors = parsed.value.object.get("refactors").?.array.items;
    for (refactors) |item| {
        try std.testing.expect(!std.mem.eql(u8, "canonicalize_capability_key_alias", item.object.get("kind").?.string));
    }
}

test "applyRepairs applies a replacement that spans lines" {
    // A replacement containing a newline applies on the same path as any other
    // repair, so a rewrite may change the shape of a statement.
    const source =
        \\function handler(req: Request): Response {
        \\  const n = 1;
        \\  return Response.json({ n: n });
        \\}
    ;
    const span = lineSpan(source, 2).?;
    const repair = Repair{
        .intent = .replace_chained_ternary_with_match,
        .start_offset = span.start,
        .end_offset = span.end,
        .line = 2,
        .column = 3,
        .message = "",
        .replacement = "  const a = 1;\n  const n = a;",
        .original = "  const n = 1;",
    };
    const out = try applyRepairs(std.testing.allocator, source, &.{repair});
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.find(u8, out, "const a = 1;\n  const n = a;") != null);
    // The lines around it are untouched, so the splice took the span and not
    // the line's neighbourhood.
    try std.testing.expect(std.mem.find(u8, out, "function handler(req: Request): Response {") != null);
    try std.testing.expect(std.mem.find(u8, out, "return Response.json({ n: n });") != null);
}

test "applyRepairs applies two repairs on one line when their spans are disjoint" {
    // The line-keyed applier refused this pair for a reason that was about the
    // applier and not about the program: it walked lines, so one line could
    // carry one rewrite. Two disjoint spans are two independent edits, and the
    // overlap rule is what decides them now.
    const source = "const pair = [alpha, beta];\n";
    const alpha_start = std.mem.find(u8, source, "alpha").?;
    const beta_start = std.mem.find(u8, source, "beta").?;
    const first = Repair{
        .intent = .replace_let_with_const,
        .start_offset = alpha_start,
        .end_offset = alpha_start + "alpha".len,
        .line = 1,
        .column = 1,
        .message = "",
        .replacement = "one",
        .original = "alpha",
    };
    const second = Repair{
        .intent = .replace_let_with_const,
        .start_offset = beta_start,
        .end_offset = beta_start + "beta".len,
        .line = 1,
        .column = 1,
        .message = "",
        .replacement = "two",
        .original = "beta",
    };
    const out = try applyRepairs(std.testing.allocator, source, &.{ first, second });
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("const pair = [one, two];\n", out);

    // And the same two spans overlapping is still refused, so the pair above
    // passes because the spans are disjoint and not because the rule went away.
    const overlapping = Repair{
        .intent = .replace_let_with_const,
        .start_offset = alpha_start,
        .end_offset = beta_start + "beta".len,
        .line = 1,
        .column = 1,
        .message = "",
        .replacement = "one, two",
        .original = source[alpha_start .. beta_start + "beta".len],
    };
    try std.testing.expectError(
        error.OverlappingRepairs,
        applyRepairs(std.testing.allocator, source, &.{ first, overlapping }),
    );
}

test "applyRepairs rejects a stale snapshot on a line-derived span" {
    const source =
        \\function handler(req: Request): Response {
        \\  const count = 1;
        \\  return Response.json({ count: count });
        \\}
    ;
    const span = lineSpan(source, 2).?;
    const repair = Repair{
        .intent = .replace_let_with_const,
        .start_offset = span.start,
        .end_offset = span.end,
        .line = 2,
        .column = 3,
        .message = "let binding is never reassigned",
        .replacement = "  const count = 1;",
        .original = "  let count = 1;",
    };
    try std.testing.expectError(error.StaleRepair, applyRepairs(std.testing.allocator, source, &.{repair}));
}

test "applyRepairs rejects two repairs covering the same bytes" {
    const source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
    ;
    const span = lineSpan(source, 2).?;
    const first = Repair{
        .intent = .replace_let_with_const,
        .start_offset = span.start,
        .end_offset = span.end,
        .line = 2,
        .column = 3,
        .message = "let binding is never reassigned",
        .replacement = "  const count = 1;",
        .original = "  let count = 1;",
    };
    const second = Repair{
        .intent = .canonicalize_capability_key_alias,
        .start_offset = span.start,
        .end_offset = span.end,
        .line = 2,
        .column = 1,
        .message = "make capability key alias compiler-visible",
        .replacement = "  const count = 1;",
        .original = "  let count = 1;",
    };
    try std.testing.expectError(error.OverlappingRepairs, applyRepairs(std.testing.allocator, source, &.{ first, second }));
}

test "applyRepairs applies repairs on several lines and edit simulation stays clean" {
    const source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  const items = [1, 2];
        \\  for (let item of items) {
        \\    Response.json({ item: item });
        \\  }
        \\  return Response.json({ count: count });
        \\}
    ;
    const first_span = lineSpan(source, 2).?;
    const second_span = lineSpan(source, 4).?;
    const first = Repair{
        .intent = .replace_let_with_const,
        .start_offset = first_span.start,
        .end_offset = first_span.end,
        .line = 2,
        .column = 3,
        .message = "let binding is never reassigned",
        .replacement = "  const count = 1;",
        .original = "  let count = 1;",
    };
    const second = Repair{
        .intent = .canonicalize_for_of_const,
        .start_offset = second_span.start,
        .end_offset = second_span.end,
        .line = 4,
        .column = 3,
        .message = "for-of binding uses let",
        .replacement = "  for (const item of items) {",
        .original = "  for (let item of items) {",
    };
    const proposed = try applyRepairs(std.testing.allocator, source, &.{ first, second });
    defer std.testing.allocator.free(proposed);
    try std.testing.expect(std.mem.find(u8, proposed, "let ") == null);

    // Both lets are rewritten and no canonical diagnostic remains: re-collecting
    // on the multi-line rewrite yields zero refactors. (edit_simulate's
    // new_count would also count the latent ZTS500 this Spec-less handler always
    // had, which the rewrite did not introduce.)
    var after = try collectFromSource(std.testing.allocator, proposed, "handler.ts");
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after.repairs.items.len);
}

test "invalid applied replacement is caught by edit simulation" {
    const source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
    ;
    const bad_span = lineSpan(source, 2).?;
    const bad = Repair{
        .intent = .replace_let_with_const,
        .start_offset = bad_span.start,
        .end_offset = bad_span.end,
        .line = 2,
        .column = 3,
        .message = "let binding is never reassigned",
        .replacement = "  const = ;",
        .original = "  let count = 1;",
    };
    const proposed = try applyRepairs(std.testing.allocator, source, &.{bad});
    defer std.testing.allocator.free(proposed);

    var simulated = try edit_simulate.simulate(std.testing.allocator, .{
        .file = "handler.ts",
        .content = proposed,
        .before = source,
    });
    defer simulated.deinit(std.testing.allocator);
    try std.testing.expect(simulated.new_count > 0);
    // `const = ;` is a parse error (ZTS003) on the edited line, line 2.
    var saw_parse_error = false;
    for (simulated.violations.items) |v| {
        if (v.introduced_by_patch and v.line == 2 and std.mem.eql(u8, v.code, "ZTS003")) saw_parse_error = true;
    }
    try std.testing.expect(saw_parse_error);
}

test "collect output can clear canonical diagnostic through edit simulation" {
    const source =
        \\const parse = (x: number): number => x;
        \\function handler(req: Request): Response {
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({ a: a, b: b });
        \\}
    ;
    var preview = try collectFromSource(std.testing.allocator, source, "handler.ts");
    defer preview.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), preview.repairs.items.len);
    try std.testing.expectEqual(RepairIntent.replace_arrow_with_function, preview.repairs.items[0].intent);

    const proposed = try std.testing.allocator.print(
        \\{s}
        \\function handler(req: Request): Response {{
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({{ a, b }});
        \\}}
    , .{preview.repairs.items[0].replacement});
    defer std.testing.allocator.free(proposed);

    // Applying the refactor clears the canonical diagnostic: re-collecting on
    // the rewritten source yields no further refactor. (Asserting on the full
    // diagnostic total would be wrong: removing the masking strict error
    // unmasks a latent ZTS500 spec-discharge diagnostic this handler always
    // had, which the rewrite did not introduce.)
    var after = try collectFromSource(std.testing.allocator, proposed, "handler.ts");
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after.repairs.items.len);
}

test "collect output can clear capability alias diagnostic through edit simulation" {
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  let key = "API_KEY";
        \\  const value = env(key);
        \\  return Response.json({ value: value });
        \\}
    ;
    var preview = try collectFromSource(std.testing.allocator, source, "handler.ts");
    defer preview.deinit(std.testing.allocator);
    // The single `let key` alias yields exactly one capability-key repair.
    try std.testing.expectEqual(@as(usize, 1), preview.repairs.items.len);
    try std.testing.expectEqual(RepairIntent.canonicalize_capability_key_alias, preview.repairs.items[0].intent);

    var proposed = try std.ArrayList(u8).initCapacity(std.testing.allocator, source.len + 8);
    defer proposed.deinit(std.testing.allocator);
    try proposed.appendSlice(std.testing.allocator, "import { env } from \"zttp:env\";\n");
    try proposed.appendSlice(std.testing.allocator, "function handler(req: Request): Response {\n");
    try proposed.appendSlice(std.testing.allocator, preview.repairs.items[0].replacement);
    try proposed.appendSlice(std.testing.allocator, "\n");
    try proposed.appendSlice(std.testing.allocator, "  const value = env(key);\n");
    try proposed.appendSlice(std.testing.allocator, "  return Response.json({ value: value });\n");
    try proposed.appendSlice(std.testing.allocator, "}\n");

    // Re-collecting on the rewritten source yields no further refactor: the
    // capability-alias canonical diagnostic is cleared by the rewrite.
    var after = try collectFromSource(std.testing.allocator, proposed.items, "handler.ts");
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), after.repairs.items.len);
}

test "normalizeSource fixes avoidable let to const and is fully canonical" {
    const source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(nr.iterations >= 1);
    try std.testing.expectEqual(@as(u32, 0), nr.residual);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const count = 1;") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "let count") == null);
}

test "normalizeSource records the rewrite trace" {
    const source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.rewrite_trace.items.len >= 1);
    try std.testing.expectEqual(RepairIntent.replace_let_with_const, nr.rewrite_trace.items[0]);
}

fn validateMigrationCandidateForTest(
    allocator: std.mem.Allocator,
    original: []const u8,
    context_original: []const u8,
    typed_source: []const u8,
    candidate: []const u8,
    intents: []const RepairIntent,
) !bool {
    var owner: zts.DirectCheckSource = undefined;
    try owner.initCompileInPlace(allocator, allocator, original, "handler.ts");
    defer owner.deinit();
    const records = owner.legacyRepairRecords();
    var capture = MigrationValidationCapture{
        .allocator = allocator,
        .original_source = context_original,
        .original_ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
        .original_atoms = &owner.atoms,
        .original_scopes = &owner.parser.scopes,
        .original_store = &owner.parser.type_store,
        .declarations = records.declarations,
        .asserts = records.asserts,
        .matches = records.matches,
        .match_arms = records.match_arms,
        .typed_source = typed_source,
        .typed_diagnostics = &.{},
        .candidate_source = candidate,
        .intents = intents,
    };
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, candidate, "handler.ts", .{
        .json_mode = true,
        .analysis_observer = capture.observer(),
    });
    defer check.deinit(allocator);
    if (check.analyzer_error) |err| return err;
    return capture.observed and capture.validated;
}

test "M4 accepts an exact mixed batch and refuses unrelated candidate bytes" {
    const original =
        "structural Command = { kind: string };\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert command.kind !== \"\";\n" ++
        "  return match (command) { when { kind: \"echo\" }: \"yes\", default: \"no\" };\n" ++
        "}\n";
    const exact =
        "import { match, assert } from \"zttp:core\";\n" ++
        "type Command = { kind: string };\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert(command.kind !== \"\");\n" ++
        "  return match(command).with({ kind: \"echo\" }, () => \"yes\").otherwise(() => \"no\");\n" ++
        "}\n";
    const intents = [_]RepairIntent{ .replace_legacy_declaration, .replace_legacy_assert, .replace_legacy_match };
    try std.testing.expect(try validateMigrationCandidateForTest(std.testing.allocator, original, original, exact, exact, &intents));
    const tampered = exact ++ "const unrelated = 1;\n";
    try std.testing.expect(!try validateMigrationCandidateForTest(std.testing.allocator, original, original, exact, tampered, &intents));
    const wrong_original = original ++ "\n";
    try std.testing.expect(!try validateMigrationCandidateForTest(std.testing.allocator, original, wrong_original, exact, exact, &intents));
}

test "normalizeSource migrates legacy declarations assertions and match callbacks" {
    const source =
        "structural Command = { kind: string; text: string };\n" ++
        "nominal UserId = string;\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert command.text !== \"\";\n" ++
        "  return match (command) { when { kind: \"echo\", text }: text, default: \"none\" };\n" ++
        "}\n";
    const expected =
        "import type { Nominal } from \"zttp:core\";\n" ++
        "import { match, assert } from \"zttp:core\";\n" ++
        "type Command = { kind: string; text: string };\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Nominal<string, typeof userIdBrand>;\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert(command.text !== \"\");\n" ++
        "  return match(command).with({ kind: \"echo\" }, (matchValue) => { const text = matchValue.text; return text; }).otherwise(() => \"none\");\n" ++
        "}\n";

    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);

    var again = try normalizeSourceWithOptions(
        std.testing.allocator,
        normalized.canonical_source,
        "handler.ts",
        .{ .layout = false },
    );
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, again.canonical_source);
}

test "normalizeSource wraps one raw initializer after nominal declaration migration" {
    const source =
        "nominal UserId = string;\n" ++
        "function make(): UserId {\n" ++
        "  const id: UserId = \"u1\";\n" ++
        "  return id;\n" ++
        "}\n";
    const expected =
        "import { nominal } from \"zttp:core\";\n" ++
        "import type { Nominal } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Nominal<string, typeof userIdBrand>;\n" ++
        "function make(): UserId {\n" ++
        "  const id: UserId = nominal<UserId>(\"u1\");\n" ++
        "  return id;\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource wraps multiline and same-line nominal initializers by parser spans" {
    const multiline =
        "nominal UserId = string;\n" ++
        "function make(): UserId {\n" ++
        "  const id: UserId =\n" ++
        "    \"u1\";\n" ++
        "  return id;\n" ++
        "}\n";
    const multiline_expected =
        "import { nominal } from \"zttp:core\";\n" ++
        "import type { Nominal } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Nominal<string, typeof userIdBrand>;\n" ++
        "function make(): UserId {\n" ++
        "  const id: UserId =\n" ++
        "    nominal<UserId>(\"u1\");\n" ++
        "  return id;\n" ++
        "}\n";
    var multiline_result = try normalizeSourceWithOptions(
        std.testing.allocator,
        multiline,
        "handler.ts",
        .{ .layout = false },
    );
    defer multiline_result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(multiline_expected, multiline_result.canonical_source);

    const same_line =
        "nominal UserId = string;\n" ++
        "function make(): UserId { const id: UserId = \"u1\"; return id; }\n";
    const same_line_expected =
        "import { nominal } from \"zttp:core\";\n" ++
        "import type { Nominal } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Nominal<string, typeof userIdBrand>;\n" ++
        "function make(): UserId { const id: UserId = nominal<UserId>(\"u1\"); return id; }\n";
    var same_line_result = try normalizeSourceWithOptions(
        std.testing.allocator,
        same_line,
        "handler.ts",
        .{ .layout = false },
    );
    defer same_line_result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(same_line_expected, same_line_result.canonical_source);
}

test "normalizeSource maps multiple nominal edits and later brand origins" {
    const source =
        "nominal FirstId = string;\n" ++
        "const first: FirstId = \"a\"; const second: FirstId = \"b\";\n" ++
        "nominal Port = number;\n" ++
        "const port: Port = 80;\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "library.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expect(normalized.fully_canonical);
    try std.testing.expect(std.mem.find(u8, normalized.canonical_source, "nominal<FirstId>(\"a\")") != null);
    try std.testing.expect(std.mem.find(u8, normalized.canonical_source, "nominal<FirstId>(\"b\")") != null);
    try std.testing.expect(std.mem.find(u8, normalized.canonical_source, "nominal<Port>(80)") != null);
}

test "normalizeSource composes nested legacy matches inside out" {
    const source =
        "function choose(first: string, second: string): string {\n" ++
        "  return match (first) { when string: match (second) { when \"x\": \"yes\", default: \"no\" } };\n" ++
        "}\n";
    const expected =
        "import { match, P } from \"zttp:core\";\n" ++
        "function choose(first: string, second: string): string {\n" ++
        "  return match(first).with(P.string, () => match(second).with(\"x\", () => \"yes\").otherwise(() => \"no\")).exhaustive();\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource numbers the callbacks of nested legacy matches from the outside in" {
    const source =
        "type Command = { readonly kind: \"echo\"; readonly text: string } | { readonly kind: \"stop\" };\n" ++
        "function run(a: Command, b: Command): string {\n" ++
        "  return match (a) { when { kind: \"echo\", text }: match (b) { when { kind: \"echo\", text: other }: other, default: text }, default: \"none\" };\n" ++
        "}\n";
    const expected =
        "import { match } from \"zttp:core\";\n" ++
        "type Command = { readonly kind: \"echo\"; readonly text: string } | { readonly kind: \"stop\" };\n" ++
        "function run(a: Command, b: Command): string {\n" ++
        "  return match(a).with({ kind: \"echo\" }, (matchValue) => { const text = matchValue.text; return match(b).with({ kind: \"echo\" }, (matchValue2) => { const other = matchValue2.text; return other; }).otherwise(() => text); }).otherwise(() => \"none\");\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource keeps a line comment outside the generated callback suffix" {
    const source =
        "function choose(value: string): string {\n" ++
        "  return match (value) { when \"x\": \"yes\" // keep\n, default: \"no\" };\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expect(normalized.fully_canonical);
    try std.testing.expect(std.mem.find(u8, normalized.canonical_source, "\"yes\" // keep\n)") != null);
}

test "normalizeSource resolves single-quoted multiline core aliases" {
    const source =
        "import type {\n  Nominal as Branded, // }\n}\nfrom 'zttp:core';\n" ++
        "import {\n  nominal as brand,\n} from 'zttp:core';\n" ++
        "nominal UserId = string;\n" ++
        "function make(): UserId { const id: UserId = \"u1\"; return id; }\n";
    const expected =
        "import type {\n  Nominal as Branded, // }\n}\nfrom 'zttp:core';\n" ++
        "import {\n  nominal as brand,\n} from 'zttp:core';\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Branded<string, typeof userIdBrand>;\n" ++
        "function make(): UserId { const id: UserId = brand<UserId>(\"u1\"); return id; }\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource ignores brand names in strings and refuses real binding collisions" {
    const harmless =
        "nominal UserId = string;\n" ++
        "const note = \"userIdBrand\";\n";
    var harmless_result = try normalizeSourceWithOptions(
        std.testing.allocator,
        harmless,
        "handler.ts",
        .{ .layout = false },
    );
    defer harmless_result.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, harmless_result.canonical_source, "declare const userIdBrand: unique symbol;") != null);
    try std.testing.expect(harmless_result.fully_canonical);

    const collision =
        "nominal UserId = string;\n" ++
        "const userIdBrand = \"taken\";\n";
    var collision_result = try normalizeSourceWithOptions(
        std.testing.allocator,
        collision,
        "handler.ts",
        .{ .layout = false },
    );
    defer collision_result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(collision, collision_result.canonical_source);
    try std.testing.expect(!collision_result.fully_canonical);
    try std.testing.expect(collision_result.residual >= 1);
}

test "normalizeSource omits record bindings and maps record wildcard to present" {
    const source =
        "structural Input = { value: string; tag?: string };\n" ++
        "function choose(input: Input): string {\n" ++
        "  return match (input) { when { value: captured, tag: _ }: captured, default: \"missing\" };\n" ++
        "}\n";
    const expected =
        "import { match, P } from \"zttp:core\";\n" ++
        "type Input = { value: string; tag?: string };\n" ++
        "function choose(input: Input): string {\n" ++
        "  return match(input).with({ tag: P.present }, (matchValue) => { const captured = matchValue.value; return captured; }).otherwise(() => \"missing\");\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource does not wrap an already branded value twice" {
    const source =
        "import type { Nominal } from \"zttp:core\";\n" ++
        "import { nominal } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Nominal<string, typeof userIdBrand>;\n" ++
        "function handler(req: Request): Response {\n" ++
        "  const id: UserId = nominal<UserId>(\"u1\");\n" ++
        "  return Response.text(String(id));\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{ .layout = false });
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source, normalized.canonical_source);
    try std.testing.expect(!normalized.changed);
}

test "normalizeSource reuses aliased core imports for every legacy form" {
    const source =
        "import type { Nominal as Branded } from \"zttp:core\";\n" ++
        "import { nominal as brand, match as select, assert as invariant, P as Pattern } from \"zttp:core\";\n" ++
        "nominal UserId = string;\n" ++
        "function choose(value: string): UserId {\n" ++
        "  assert value !== \"\";\n" ++
        "  const id: UserId = value;\n" ++
        "  return match (value) { when string: id };\n" ++
        "}\n";
    const expected =
        "import type { Nominal as Branded } from \"zttp:core\";\n" ++
        "import { nominal as brand, match as select, assert as invariant, P as Pattern } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "type UserId = Branded<string, typeof userIdBrand>;\n" ++
        "function choose(value: string): UserId {\n" ++
        "  invariant(value !== \"\");\n" ++
        "  const id: UserId = brand<UserId>(value);\n" ++
        "  return select(value).with(Pattern.string, () => id).exhaustive();\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource preserves renamed and nested legacy binding snapshots" {
    const source =
        "structural Item = { text: string };\n" ++
        "structural Box = { item: Item; payload: { text: string } };\n" ++
        "function change(item: Item): string { item.text = \"new\"; return item.text; }\n" ++
        "function combine(a: string, b: string, c: string): string { return [a, b, c].join(\"|\"); }\n" ++
        "function choose(box: Box): string {\n" ++
        "  return match (box) { when { item, payload: { text: label } }: [combine(item.text, change(item), item.text), label].join(\"\") };\n" ++
        "}\n";
    const expected =
        "import { match } from \"zttp:core\";\n" ++
        "type Item = { text: string };\n" ++
        "type Box = { item: Item; payload: { text: string } };\n" ++
        "function change(item: Item): string { item.text = \"new\"; return item.text; }\n" ++
        "function combine(a: string, b: string, c: string): string { return [a, b, c].join(\"|\"); }\n" ++
        "function choose(box: Box): string {\n" ++
        "  return match(box).with({ payload: {  } }, (matchValue) => { const item = matchValue.item; const label = matchValue.payload.text; return [combine(item.text, change(item), item.text), label].join(\"\"); }).exhaustive();\n" ++
        "}\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, normalized.canonical_source);
}

test "normalizeSource leaves the whole source unchanged on a generated brand collision" {
    const source =
        "nominal UserId = string;\n" ++
        "const userIdBrand = \"taken\";\n";
    var normalized = try normalizeSourceWithOptions(
        std.testing.allocator,
        source,
        "handler.ts",
        .{ .layout = false },
    );
    defer normalized.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source, normalized.canonical_source);
    try std.testing.expect(!normalized.changed);
}

const NormalizationImportReader = struct {
    source: ?[]const u8,

    fn read(context: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *NormalizationImportReader = @ptrCast(@alignCast(context));
        if (!std.mem.endsWith(u8, path, "types.ts")) return error.FileNotFound;
        return allocator.dupe(u8, self.source orelse return error.FileNotFound);
    }

    fn reader(self: *NormalizationImportReader) precompile_imports.ImportReader {
        return .{ .context = self, .read = read };
    }
};

test "normalizeSource requires normalized dependency snapshots before importer migration" {
    const source =
        "import type { UserId } from \"./types.ts\";\n" ++
        "function keep(value: UserId): UserId { assert true; return value; }\n";
    var legacy_reader: NormalizationImportReader = .{ .source = "export nominal UserId = string;\n" };
    var blocked = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{
        .layout = false,
        .import_reader = legacy_reader.reader(),
    });
    defer blocked.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source, blocked.canonical_source);

    var unresolved_reader: NormalizationImportReader = .{ .source = null };
    var unresolved = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{
        .layout = false,
        .import_reader = unresolved_reader.reader(),
    });
    defer unresolved.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source, unresolved.canonical_source);

    const normalized_dependency =
        "import type { Nominal } from \"zttp:core\";\n" ++
        "declare const userIdBrand: unique symbol;\n" ++
        "export type UserId = Nominal<string, typeof userIdBrand>;\n";
    var normalized_reader: NormalizationImportReader = .{ .source = normalized_dependency };
    var migrated = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{
        .layout = false,
        .import_reader = normalized_reader.reader(),
    });
    defer migrated.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "import { assert } from \"zttp:core\";\n" ++
            "import type { UserId } from \"./types.ts\";\n" ++
            "function keep(value: UserId): UserId { assert(true); return value; }\n",
        migrated.canonical_source,
    );

    const raw_importer =
        "import type { UserId } from \"./types.ts\";\n" ++
        "function handler(req: Request): Response {\n  const id: UserId = \"u1\";\n  return Response.text(String(id));\n}\n";
    var raw_reader: NormalizationImportReader = .{ .source = normalized_dependency };
    var wrapped = try normalizeSourceWithOptions(std.testing.allocator, raw_importer, "handler.ts", .{
        .layout = false,
        .import_reader = raw_reader.reader(),
    });
    defer wrapped.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "import { nominal } from \"zttp:core\";\n" ++
            "import type { UserId } from \"./types.ts\";\n" ++
            "function handler(req: Request): Response {\n  const id: UserId = nominal<UserId>(\"u1\");\n  return Response.text(String(id));\n}\n",
        wrapped.canonical_source,
    );

    const library =
        "import type { UserId as LocalId } from \"./types.ts\";\n" ++
        "export const id: LocalId = \"u1\";\n";
    var library_reader: NormalizationImportReader = .{ .source = normalized_dependency };
    var normalized_library = try normalizeSourceWithOptions(std.testing.allocator, library, "library.ts", .{
        .layout = false,
        .import_reader = library_reader.reader(),
    });
    defer normalized_library.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "import { nominal } from \"zttp:core\";\n" ++
            "import type { UserId as LocalId } from \"./types.ts\";\n" ++
            "export const id: LocalId = nominal<LocalId>(\"u1\");\n",
        normalized_library.canonical_source,
    );
}

test "normalizeSource rewrites `=== true` comparison and is fully canonical" {
    const source =
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  if (ready === true) { return Response.text("ready"); }
        \\  return Response.text("not");
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(nr.iterations >= 1);
    try std.testing.expectEqual(@as(u32, 0), nr.residual);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "if (ready)") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "=== true") == null);

    var found = false;
    for (nr.rewrite_trace.items) |intent| {
        if (intent == .drop_redundant_bool_compare) found = true;
    }
    try std.testing.expect(found);
}

test "normalizeSource rewrites `=== false` comparison to negation" {
    const source =
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  if (ready === false) { return Response.text("not"); }
        \\  return Response.text("ready");
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "if (!ready)") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "=== false") == null);
}

test "redundant-bool-compare rewrite is behavior-equivalent (contract diff)" {
    // The non-canonical `before` carries a ZTS620 hard error, so it never
    // extracts a contract. Drive the rewriter to its canonical output, then
    // prove that output is behaviorally equivalent to an independently
    // hand-written reference handler that expresses the same two response
    // paths with the bare boolean. Both are canonical, so both extract a
    // contract; `diffContracts` compares the observable behavior.
    const before =
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  if (ready === true) { return Response.text("ready"); }
        \\  return Response.text("not");
        \\}
    ;
    const reference =
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  if (ready) { return Response.text("ready"); }
        \\  return Response.text("not");
        \\}
    ;

    var nr = try normalizeSource(std.testing.allocator, before, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);

    var lhs = try precompile.runCheckOnlyFromSourceWithOptions(std.testing.allocator, nr.canonical_source, "handler.ts", .{
        .json_mode = true,
    });
    defer lhs.deinit(std.testing.allocator);
    var rhs = try precompile.runCheckOnlyFromSourceWithOptions(std.testing.allocator, reference, "handler.ts", .{
        .json_mode = true,
    });
    defer rhs.deinit(std.testing.allocator);

    const lhs_contract = lhs.contract orelse return error.NoContractFromCanonicalOutput;
    const rhs_contract = rhs.contract orelse return error.NoContractFromReference;

    var diff = try zts.contract_diff.diffContracts(std.testing.allocator, &lhs_contract, &rhs_contract);
    defer diff.deinit(std.testing.allocator);
    try std.testing.expect(diff.behavioralVerdict().isSafeNoOp());
}

test "normalizeSource leaves effectful ternary as an unavailable residual" {
    // ZTS612 cannot use the pure-expression M3 kernel. A planned method is not
    // an edit, even though the scanner can spell a candidate.
    const source =
        \\function fallbackStatus(): number { return 500; }
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const status = ok ? 200 : fallbackStatus();
        \\  return Response.json({ status: status });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expectEqual(@as(u32, 1), nr.residual);
    try std.testing.expectEqual(@as(usize, 0), nr.rewrite_trace.items.len);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "ok ? 200 : fallbackStatus()") != null);
}

test "normalizeSource: ternary with a relational condition parenthesizes the whole condition" {
    // Regression guard: a bare `!!cond` mis-parses as `(!!a) === b` when the
    // condition ends in a relational/equality operator, silently flipping the
    // branch selection. The condition must be parenthesized: `!!(a === b)`.
    // (Contract-diff equivalence compares surfaces, not expression semantics,
    // so this is asserted textually.)
    const source =
        \\function handler(req: Request): Response {
        \\  const fallback = req.method === "POST";
        \\  const status = req.method === "GET" ? 200 : fallback ? 201 : 500;
        \\  return Response.json({ status: status });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond = !!(req.method === \"GET\");") != null);
    // The broken precedence form must never appear.
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "!!req.method") == null);
}

test "layout off returns the rewrite fixed point in the author's whitespace" {
    // The aggregate proof gate writes this result back as the model's own
    // edit, so a rewrite that reindented the file would land a whole-file diff
    // for one rewritten token.
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req: Request): Response {
        \\        let total = 1;
        \\        total += 2;
        \\        return Response.json({ total: total });
        \\}
    ;
    var nr = try normalizeSourceWithOptions(allocator, source, "handler.ts", .{ .layout = false });
    defer nr.deinit(allocator);

    try std.testing.expect(!nr.printed);
    try std.testing.expect(nr.printer_refusal == null);
    // The rewrite fired: `+=` is not canonical.
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "total = total + 2;") != null);
    // The author's eight-space indent is still there.
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "\n        return Response.json") != null);
}

test "layout on lays the same source out" {
    const allocator = std.testing.allocator;
    const source =
        \\function handler(req: Request): Response {
        \\        let total = 1;
        \\        total += 2;
        \\        return Response.json({ total: total });
        \\}
    ;
    var nr = try normalizeSource(allocator, source, "handler.ts");
    defer nr.deinit(allocator);

    try std.testing.expect(nr.printed);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "\n  return Response.json") != null);
}

test "normalizeSource is idempotent on a reused arrow helper" {
    const source =
        \\const parse = (x: number): number => x;
        \\function handler(req: Request): Response {
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({ a: a, b: b });
        \\}
    ;
    var first = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(first.fully_canonical);
    try std.testing.expect(std.mem.find(u8, first.canonical_source, "function parse") != null);

    var second = try normalizeSource(std.testing.allocator, first.canonical_source, "handler.ts");
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(first.canonical_source, second.canonical_source);
    // A normalized handler is a fixed point: re-normalizing applies nothing.
    try std.testing.expectEqual(@as(u32, 0), second.iterations);
}

test "normalizeSource leaves a chained ternary in an arrow body unrepaired" {
    // The ternary is not the whole value of a `const` or a `return`, so a
    // binding before the statement would not be exact. The finding stays.
    const source =
        \\function handler(req: Request): Response {
        \\  const signs = [3, 0].map((x: number): number => x > 0 ? 1 : x === 0 ? 0 : -1);
        \\  return Response.json({ signs: signs });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expectEqual(@as(u32, 1), nr.residual);
    try std.testing.expectEqual(@as(usize, 0), nr.rewrite_trace.items.len);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "x > 0 ? 1 : x === 0 ? 0 : -1") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "match") == null);
}

test "normalizeSource binds the condition inside a function that replaces an arrow" {
    // `replace_arrow_with_function` leaves `{ return c ? a : b; }` on one
    // line. The binding goes after the `{`, before the `return`.
    const source =
        \\const clamp = (x: number): number => x > 0 ? 1 : x === 0 ? 0 : -1;
        \\function handler(req: Request): Response {
        \\  const v = clamp(2);
        \\  return Response.json({ v: v });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond = !!(x > 0);") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "return matchTernary(\n    cond,\n  ).with(true, () =>") != null);
}

test "scanOperandTokenBack refuses a member tail of a call/index chain" {
    // `obj().foo`: the `.` before `foo` is preceded by `)`, so the operand
    // cannot be bounded line-locally. Refuse rather than return the partial
    // `foo` (which would splice `!foo` after `obj().`, producing `obj().!foo`).
    const line = "  const ok = obj().foo === false;";
    const foo_end = std.mem.find(u8, line, "foo").? + 3;
    try std.testing.expectEqual(@as(?usize, null), scanOperandTokenBack(line, foo_end));
    // A plain dotted chain is still accepted.
    const ok_line = "  const ok = a.b.c === true;";
    const c_end = std.mem.find(u8, ok_line, "c ").? + 1;
    try std.testing.expect(scanOperandTokenBack(ok_line, c_end) != null);
}

// ---------------------------------------------------------------------------
// ZTS612 ternary -> match (span-keyed)
// ---------------------------------------------------------------------------

test "applyRepairs splices a single span and validates the snapshot" {
    const source = "const x = a ? 1 : 2;\n";
    const rw = Repair{
        .intent = .replace_chained_ternary_with_match,
        .start_offset = 0,
        .end_offset = 19,
        .replacement = try std.testing.allocator.dupe(u8, "const cond = !!(a);\nconst x = match (cond) { when true: 1, default: 2 }"),
        .original = try std.testing.allocator.dupe(u8, "const x = a ? 1 : 2"),
    };
    var rws = [_]Repair{rw};
    defer for (&rws) |*r| r.deinit(std.testing.allocator);
    const out = try applyRepairs(std.testing.allocator, source, &rws);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("const cond = !!(a);\nconst x = match (cond) { when true: 1, default: 2 };\n", out);
}

test "applyRepairs rejects a stale snapshot" {
    const source = "const x = a ? 1 : 2;\n";
    var rw = Repair{
        .intent = .replace_chained_ternary_with_match,
        .start_offset = 10,
        .end_offset = 19,
        .replacement = try std.testing.allocator.dupe(u8, "X"),
        .original = try std.testing.allocator.dupe(u8, "b ? 1 : 2"), // wrong
    };
    defer rw.deinit(std.testing.allocator);
    var rws = [_]Repair{rw};
    try std.testing.expectError(error.StaleRepair, applyRepairs(std.testing.allocator, source, &rws));
}

test "applyRepairs rejects overlapping spans" {
    const source = "abcdefghij";
    var a = Repair{
        .intent = .replace_chained_ternary_with_match,
        .start_offset = 0,
        .end_offset = 5,
        .replacement = try std.testing.allocator.dupe(u8, "X"),
        .original = try std.testing.allocator.dupe(u8, "abcde"),
    };
    var b = Repair{
        .intent = .replace_chained_ternary_with_match,
        .start_offset = 3,
        .end_offset = 8,
        .replacement = try std.testing.allocator.dupe(u8, "Y"),
        .original = try std.testing.allocator.dupe(u8, "defgh"),
    };
    defer a.deinit(std.testing.allocator);
    defer b.deinit(std.testing.allocator);
    var rws = [_]Repair{ a, b };
    try std.testing.expectError(error.OverlappingRepairs, applyRepairs(std.testing.allocator, source, &rws));
}

test "lineColToOffset maps a 1-based position to a byte offset" {
    const source = "ab\ncde\nfgh";
    try std.testing.expectEqual(@as(?usize, 0), lineColToOffset(source, 1, 1));
    try std.testing.expectEqual(@as(?usize, 4), lineColToOffset(source, 2, 2)); // 'd'
    try std.testing.expectEqual(@as(?usize, 7), lineColToOffset(source, 3, 1)); // 'f'
    try std.testing.expectEqual(@as(?usize, null), lineColToOffset(source, 9, 1));
}

test "ternaryToMatchRewrite builds the canonical match form for a const initializer" {
    const source = "  const status = ok ? 200 : 500;\n";
    // `?` is at 1-based column 21 on line 1.
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 1, 21, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("  const status = ok ? 200 : 500", rw.original);
    try std.testing.expectEqualStrings(
        "import { match as matchTernary } from \"zttp:core\";\n  const cond = !!(ok);\n  const status = matchTernary(cond).with(true, () => 200).otherwise(() => 500)",
        rw.replacement,
    );
    try std.testing.expectEqual(@as(usize, 0), rw.start_offset);
    try std.testing.expectEqual(RepairIntent.replace_chained_ternary_with_match, rw.intent);
}

test "ternaryToMatchRewrite binds inside a one-line function body" {
    const source = "function f(x: number): number { return ok ? 1 : 2; }\n";
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 1, 43, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("function f(x: number): number { return ok ? 1 : 2", rw.original);
    try std.testing.expectEqualStrings(
        "import { match as matchTernary } from \"zttp:core\";\nfunction f(x: number): number { const cond = !!(ok); return matchTernary(cond).with(true, () => 1).otherwise(() => 2)",
        rw.replacement,
    );
    try std.testing.expectEqual(@as(usize, 0), rw.start_offset);
}

test "ternaryToMatchRewrite takes a fresh name when the base name is taken" {
    const source = "  const cond = 1;\n  const status = ok ? 200 : 500;\n";
    // `?` is at 1-based column 21 on line 2.
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 2, 21, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "import { match as matchTernary } from \"zttp:core\";\n  const cond = 1;\n  const cond2 = !!(ok);\n  const status = matchTernary(cond2).with(true, () => 200).otherwise(() => 500)",
        rw.replacement,
    );
}

test "ternaryToMatchRewrite avoids the name of another repair in the same pass" {
    const source = "  const status = ok ? 200 : 500;\n";
    var earlier = Repair{
        .intent = .replace_chained_ternary_with_match,
        .replacement = try std.testing.allocator.dupe(u8, "const cond = !!(a);\nconst x = match (cond) { when true: 1, default: 2 }"),
        .original = try std.testing.allocator.dupe(u8, "const x = a ? 1 : 2"),
    };
    defer earlier.deinit(std.testing.allocator);
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 1, 21, .replace_chained_ternary_with_match, "ZTS621", &.{earlier});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "import { match as matchTernary } from \"zttp:core\";\n  const cond2 = !!(ok);\n  const status = matchTernary(cond2).with(true, () => 200).otherwise(() => 500)",
        rw.replacement,
    );
}

test "ternaryToMatchRewrite refuses a ternary that is not the whole value of a statement" {
    const Case = struct { source: []const u8, column: u32 };
    // An object literal value, an argument, an arrow body, a larger
    // expression, and a statement that does not begin the line.
    const cases = [_]Case{
        .{ .source = "  const o = { code: ok ? 200 : 500 };\n", .column = 24 },
        .{ .source = "  const o = f(ok ? 200 : 500);\n", .column = 18 },
        .{ .source = "  const f = (x: number) => ok ? 200 : 500;\n", .column = 31 },
        .{ .source = "  const n = 1 + (ok ? 200 : 500);\n", .column = 21 },
        .{ .source = "  if (a) return ok ? 200 : 500;\n", .column = 20 },
    };
    for (cases) |case| {
        try std.testing.expectError(
            error.UnsupportedRefactor,
            ternaryToMatchRewrite(std.testing.allocator, case.source, 1, case.column, .replace_chained_ternary_with_match, "ZTS621", &.{}),
        );
    }
}

test "ternaryToMatchRewrite handles a return-position ternary" {
    const source = "  return ok ? Response.text(\"y\") : Response.text(\"n\");\n";
    // `?` after `ok` is at column 13.
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 1, 13, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("  return ok ? Response.text(\"y\") : Response.text(\"n\")", rw.original);
    try std.testing.expectEqualStrings(
        "import { match as matchTernary } from \"zttp:core\";\n  const cond = !!(ok);\n  return matchTernary(cond).with(true, () => Response.text(\"y\")).otherwise(() => Response.text(\"n\"))",
        rw.replacement,
    );
}

test "ternaryToMatchRewrite reuses a resolved core alias" {
    const source = "import { match as choose } from \"zttp:core\";\nconst status = ok ? 200 : 500;\n";
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 2, 19, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("const status = ok ? 200 : 500", rw.original);
    try std.testing.expectEqualStrings(
        "const cond = !!(ok);\nconst status = choose(cond).with(true, () => 200).otherwise(() => 500)",
        rw.replacement,
    );
    try std.testing.expectEqual(@as(usize, 45), rw.start_offset);
}

test "ternaryToMatchRewrite gives a new import a fresh alias" {
    const source = "const matchTernary = 1;\nconst status = ok ? 200 : 500;\n";
    var rw = try ternaryToMatchRewrite(std.testing.allocator, source, 2, 19, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer rw.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(
        u8,
        rw.replacement,
        "import { match as matchTernary2 } from \"zttp:core\";\n",
    ));
    try std.testing.expect(std.mem.find(u8, rw.replacement, "matchTernary2(cond).with") != null);
}

fn replaceTestRepairText(repair: *Repair, replacement: []const u8) !void {
    std.testing.allocator.free(repair.replacement);
    repair.replacement = try std.testing.allocator.dupe(u8, replacement);
}

fn m3RepairSelected(source: []const u8, repair: Repair) !bool {
    const selected = try selectValidated(
        std.testing.allocator,
        source,
        &.{repair},
        "handler.ts",
        null,
        null,
        null,
    );
    defer std.testing.allocator.free(selected);
    return selected.len == 1;
}

test "source-aware M3 refuses semantic and callback near misses" {
    const source =
        \\import { match as choose } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  const fallback = req.method === "POST";
        \\  const value = ready ? "yes" : fallback ? "maybe" : "no";
        \\  return Response.text(value);
        \\}
    ;

    var accepted = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer accepted.deinit(std.testing.allocator);
    try std.testing.expect(try m3RepairSelected(source, accepted));

    var wrong_condition = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer wrong_condition.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &wrong_condition,
        "const cond = !!(fallback);\n  const value = choose(cond).with(true, () => \"yes\").otherwise(() => fallback ? \"maybe\" : \"no\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, wrong_condition));

    var swapped = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer swapped.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &swapped,
        "const cond = !!(ready);\n  const value = choose(cond).with(true, () => fallback ? \"maybe\" : \"no\").otherwise(() => \"yes\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, swapped));

    var callback_parameter = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer callback_parameter.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &callback_parameter,
        "const cond = !!(ready);\n  const value = choose(cond).with(true, (selected) => \"yes\").otherwise(() => fallback ? \"maybe\" : \"no\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, callback_parameter));

    var callback_block = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer callback_block.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &callback_block,
        "const cond = !!(ready);\n  const value = choose(cond).with(true, () => { return \"yes\"; }).otherwise(() => fallback ? \"maybe\" : \"no\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, callback_block));

    var wrong_subject = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer wrong_subject.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &wrong_subject,
        "const cond = !!(ready);\n  const value = choose(ready).with(true, () => \"yes\").otherwise(() => fallback ? \"maybe\" : \"no\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, wrong_subject));

    var callback_call = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer callback_call.deinit(std.testing.allocator);
    try replaceTestRepairText(
        &callback_call,
        "const cond = !!(ready);\n  const value = choose(cond).with(true, () => String(\"yes\")).otherwise(() => fallback ? \"maybe\" : \"no\")",
    );
    try std.testing.expect(!try m3RepairSelected(source, callback_call));

    var wrong_diagnostic = try ternaryToMatchRewrite(std.testing.allocator, source, 5, 23, .replace_chained_ternary_with_match, "ZTS621", &.{});
    defer wrong_diagnostic.deinit(std.testing.allocator);
    wrong_diagnostic.diagnostic_code = "ZTS612";
    try std.testing.expect(!try m3RepairSelected(source, wrong_diagnostic));
}

test "applyStatementIntent writes an admitted fluent ternary repair" {
    const source =
        \\function handler(req: Request): Response {
        \\  const ready = req.method === "GET";
        \\  const value = ready ? "yes" : req.method === "POST" ? "maybe" : "no";
        \\  return Response.text(value);
        \\}
    ;
    const repaired = try applyStatementIntent(
        std.testing.allocator,
        source,
        "handler.ts",
        .replace_chained_ternary_with_match,
        3,
    );
    defer std.testing.allocator.free(repaired);
    try std.testing.expect(std.mem.startsWith(
        u8,
        repaired,
        "import { match as matchTernary } from \"zttp:core\";\n",
    ));
    try std.testing.expect(std.mem.find(u8, repaired, "matchTernary(cond).with(true, () => \"yes\")") != null);
    try std.testing.expect(std.mem.find(u8, repaired, ".otherwise(() => req.method === \"POST\" ? \"maybe\" : \"no\")") != null);
}

test "ternaryToMatchRewrite refuses an optional chain and a nullish operator" {
    // `?.` is at column 4; `??` is at column 4 in the second source.
    const oc = "  a?.b;\n";
    try std.testing.expectError(error.UnsupportedRefactor, ternaryToMatchRewrite(std.testing.allocator, oc, 1, 4, .replace_chained_ternary_with_match, "ZTS621", &.{}));
    const nc = "  a ?? b;\n";
    try std.testing.expectError(error.UnsupportedRefactor, ternaryToMatchRewrite(std.testing.allocator, nc, 1, 5, .replace_chained_ternary_with_match, "ZTS621", &.{}));
}

test "normalizeSource ternary rewrite is behavior-equivalent (contract diff)" {
    // The non-canonical `before` carries a ZTS612 hard error, so it never
    // extracts a contract. Normalize it to the canonical `match` form, then
    // prove that output is behaviorally equivalent to an independently
    // hand-written reference handler that expresses the same two response
    // paths with a `match`. Both are canonical, so both extract a contract;
    // `diffContracts` compares the observable behavior.
    const before =
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const message = ok ? "ready" : req.method === "POST" ? "post" : "not";
        \\  return Response.text(message);
        \\}
    ;
    const reference =
        \\import { match as matchTernary } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const cond = !!(ok);
        \\  const message = matchTernary(cond).with(true, () => "ready").otherwise(() => req.method === "POST" ? "post" : "not");
        \\  return Response.text(message);
        \\}
    ;

    var nr = try normalizeSource(std.testing.allocator, before, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);

    var lhs = try precompile.runCheckOnlyFromSourceWithOptions(std.testing.allocator, nr.canonical_source, "handler.ts", .{
        .json_mode = true,
    });
    defer lhs.deinit(std.testing.allocator);
    var rhs = try precompile.runCheckOnlyFromSourceWithOptions(std.testing.allocator, reference, "handler.ts", .{
        .json_mode = true,
    });
    defer rhs.deinit(std.testing.allocator);

    const lhs_contract = lhs.contract orelse return error.NoContractFromCanonicalOutput;
    const rhs_contract = rhs.contract orelse return error.NoContractFromReference;

    var diff = try zts.contract_diff.diffContracts(std.testing.allocator, &lhs_contract, &rhs_contract);
    defer diff.deinit(std.testing.allocator);
    try std.testing.expect(diff.behavioralVerdict().isSafeNoOp());
}

test "normalizeSource unchains a right-associative nested ternary and stops" {
    // `a ? x : b ? y : z` is two ternaries. Only the outer one is a defect: a
    // conditional expression may not be an arm of another (spec 5.4). Rewriting
    // it leaves the inner `b ? y : z` standing alone, at which point it is a
    // pure unchained `?:` and therefore idiomatic. The fixed point keeps it.
    const source =
        \\function handler(req: Request): Response {
        \\  const a = req.method === "GET";
        \\  const b = req.method === "POST";
        \\  const status = a ? 200 : b ? 201 : 500;
        \\  return Response.json({ status: status });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expectEqual(@as(u32, 0), nr.residual);
    try std.testing.expect(std.mem.startsWith(u8, nr.canonical_source, "import { match as matchTernary } from \"zttp:core\";\n"));
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond = !!(a);") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const status = matchTernary(") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "() => 200") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, ".otherwise(() => b ? 201 : 500)") != null);

    // Idempotence: the normalized output is a fixed point.
    var again = try normalizeSource(std.testing.allocator, nr.canonical_source, "handler.ts");
    defer again.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(nr.canonical_source, again.canonical_source);
    try std.testing.expectEqual(@as(u32, 0), again.iterations);
}

test "normalizeSource ternary rewrite preserves strings containing ? and :" {
    // The chained form is the vehicle, so the scanner has to find the outer
    // `:` past both the strings' punctuation and the inner ternary's own
    // `?`/`:`. The inner ternary survives as an idiomatic pure `?:`.
    const source =
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const alt = req.method === "POST";
        \\  const msg = ok ? "yes? a:b" : alt ? "no:x?y" : "z";
        \\  return Response.text(msg);
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "() => \"yes? a:b\"") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, ".otherwise(() => alt ? \"no:x?y\" : \"z\")") != null);
}

test "normalizeSource leaves a chained ternary in an object-literal value unrepaired" {
    const source =
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const alt = req.method === "POST";
        \\  return Response.json({ code: ok ? 200 : alt ? 201 : 500, ok: ok });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expectEqual(@as(usize, 0), nr.rewrite_trace.items.len);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "code: ok ? 200 : alt ? 201 : 500") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "match") == null);
}

test "normalizeSource binds each condition once under its own name" {
    const source =
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  const alt = req.method === "POST";
        \\  const first = ok ? 200 : alt ? 201 : 500;
        \\  const second = alt ? 1 : ok ? 2 : 3;
        \\  return Response.json({ first: first, second: second });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond = !!(ok);\n  const first = matchTernary(\n    cond,\n  ).with") != null);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond2 = !!(alt);\n  const second = matchTernary(\n    cond2,\n  ).with") != null);
}

test "normalizeSource binds the condition of a chained return ternary" {
    const source =
        \\function pick(ok: boolean, alt: boolean): number {
        \\  return ok ? 1 : alt ? 2 : 3;
        \\}
        \\function handler(req: Request): Response {
        \\  return Response.json({ n: pick(true, false) });
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.fully_canonical);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "const cond = !!(ok);\n  return matchTernary(cond).with") != null);
}

test "normalizeSource leaves a closed literal spread residual because key order is observable" {
    const source =
        \\function handler(req: Request): Response {
        \\  const next = { status: "ok", ...{ count: 1 } };
        \\  return Response.json(next);
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expectEqual(@as(usize, 0), nr.rewrite_trace.items.len);
    try std.testing.expect(std.mem.find(u8, nr.canonical_source, "status: \"ok\",") != null);
}

test "normalizeSource refuses dynamic and colliding spread moves" {
    const dynamic =
        \\function handler(req: Request): Response {
        \\  const base = { count: 1 };
        \\  const next = { status: "ok", ...base };
        \\  return Response.json(next);
        \\}
    ;
    var dynamic_result = try normalizeSource(std.testing.allocator, dynamic, "handler.ts");
    defer dynamic_result.deinit(std.testing.allocator);
    try std.testing.expect(!dynamic_result.fully_canonical);
    try std.testing.expectEqual(@as(usize, 0), dynamic_result.rewrite_trace.items.len);

    const collision =
        \\function handler(req: Request): Response {
        \\  const next = { count: 2, ...{ count: 1 } };
        \\  return Response.json(next);
        \\}
    ;
    var collision_result = try normalizeSource(std.testing.allocator, collision, "handler.ts");
    defer collision_result.deinit(std.testing.allocator);
    try std.testing.expect(!collision_result.fully_canonical);
    try std.testing.expectEqual(@as(usize, 0), collision_result.rewrite_trace.items.len);
}

// ---------------------------------------------------------------------------
test "normalizeSource reports dynamic computed access as residual diagnostic" {
    const source =
        \\function handler(req: Request): Response {
        \\  const key = req.headers["x-key"];
        \\  const value = req.headers[key];
        \\  return Response.text(value);
        \\}
    ;
    var nr = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(nr.converged);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expect(nr.residual >= 1);

    var found = false;
    for (nr.residual_diagnostics.items) |diag| {
        if (std.mem.eql(u8, diag.code, "ZTS605")) {
            found = true;
            try std.testing.expect(diag.repair_intent == null);
        }
    }
    try std.testing.expect(found);

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeNormalizeJson(&aw.writer, "handler.ts", &nr, false);
    const json = try aw.toOwnedSlice();
    defer std.testing.allocator.free(json);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const residual = (parsed.value.object.get("residualDiagnostics") orelse return error.MissingResidualDiagnostics).array;
    try std.testing.expect(residual.items.len >= 1);
    try std.testing.expectEqualStrings("ZTS605", residual.items[0].object.get("code").?.string);
}

// One non-canonical source per rewrite the normalizer can apply. Spec 4.2.1
// requires a second `normalize` of canonical source to produce identical bytes,
// and rows compose, so the failure mode that matters is a rewrite that
// oscillates or re-fires on its own output. This table is the day-one guard for
// that: `scripts/check-normalize-idempotent.sh` runs the same property over
// `examples/`, but only four example files trigger any rewrite at all, so the
// corpus alone would leave every row untested.
//
// Add a row here whenever a rewrite is added. `iterations >= 1` on the first
// pass is asserted so a source that silently stops triggering its rewrite fails
// loudly instead of passing as a vacuous fixed point.
const NormalizeCase = struct { name: []const u8, source: []const u8 };

const normalize_cases = [_]NormalizeCase{
    .{
        .name = "let -> const",
        .source =
        \\function handler(req: Request): Response {
        \\  let n = 1;
        \\  return Response.json({ n: n });
        \\}
        ,
    },
    .{
        .name = "for-of let -> const",
        .source =
        \\function handler(req: Request): Response {
        \\  const items = ["a", "b"];
        \\  for (let item of items) {
        \\    Response.text(item);
        \\  }
        \\  return Response.text("done");
        \\}
        ,
    },
    .{
        .name = "reused arrow helper -> named function",
        .source =
        \\const parse = (x: number): number => x;
        \\function handler(req: Request): Response {
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({ a: a, b: b });
        \\}
        ,
    },
    .{
        .name = "compound assignment -> explicit",
        .source =
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  n += 1;
        \\  return Response.json({ n: n });
        \\}
        ,
    },
    .{
        .name = "redundant bool compare",
        .source =
        \\function handler(req: Request): Response {
        \\  const ok = req.method === "GET";
        \\  if (ok === true) {
        \\    return Response.text("yes");
        \\  }
        \\  return Response.text("no");
        \\}
        ,
    },
    .{
        .name = "chained ternary -> match",
        .source =
        \\function handler(req: Request): Response {
        \\  const a = req.method === "GET";
        \\  const b = req.method === "POST";
        \\  const status = a ? 200 : b ? 201 : 500;
        \\  return Response.json({ status: status });
        \\}
        ,
    },
};

test "normalize keeps exact typed source bytes at its public boundary" {
    const source =
        \\function handler(req: Request): Response {
        \\        const message: { text :  string } = {text:'ready'};
        \\        return Response.json(message);
        \\}
    ;
    const expected =
        \\function handler(req: Request): Response {
        \\  const message: { text :  string } = { text: "ready" };
        \\  return Response.json(message);
        \\}
        \\
    ;
    var result = try normalizeSource(std.testing.allocator, source, "handler.ts");
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.printed);
    try std.testing.expectEqualStrings(expected, result.canonical_source);
}

test "normalize is byte-idempotent over every rewrite" {
    for (normalize_cases) |case| {
        var once = try normalizeSource(std.testing.allocator, case.source, "handler.ts");
        defer once.deinit(std.testing.allocator);

        if (once.iterations == 0) {
            std.debug.print("\ncase '{s}' triggered no rewrite\n", .{case.name});
            return error.CaseNoLongerTriggersRewrite;
        }

        var twice = try normalizeSource(std.testing.allocator, once.canonical_source, "handler.ts");
        defer twice.deinit(std.testing.allocator);

        if (!std.mem.eql(u8, once.canonical_source, twice.canonical_source)) {
            std.debug.print(
                "\ncase '{s}' is not idempotent\n--- once ---\n{s}\n--- twice ---\n{s}\n",
                .{ case.name, once.canonical_source, twice.canonical_source },
            );
            return error.NormalizeNotIdempotent;
        }
        // A fixed point applies nothing on the second pass, which is stricter
        // than byte-equality alone: a rewrite that undid itself would produce
        // equal bytes with a non-zero iteration count.
        if (twice.iterations != 0) {
            std.debug.print("\ncase '{s}' still rewrites on pass 2\n", .{case.name});
            return error.NormalizeNotAtFixedPoint;
        }
    }
}

test "compoundAssignReplacement parenthesizes a compound rhs to preserve precedence" {
    const allocator = std.testing.allocator;

    // A single atom needs no parens (and must not gain any, to match the
    // canonical form and the existing repair tests).
    {
        const out = try compoundAssignReplacement(allocator, "  n += 1;");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("  n = n + 1;", out);
    }
    {
        const out = try compoundAssignReplacement(allocator, "  state.total *= factor;");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("  state.total = state.total * factor;", out);
    }

    // A compound rhs MUST be parenthesized: without parens this reassociates to
    // (total - fee) + tax and silently changes the value.
    {
        const out = try compoundAssignReplacement(allocator, "  total -= fee + tax;");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("  total = total - (fee + tax);", out);
    }
    {
        const out = try compoundAssignReplacement(allocator, "  x /= a * b;");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("  x = x / (a * b);", out);
    }
    // No trailing semicolon: still parenthesized.
    {
        const out = try compoundAssignReplacement(allocator, "  x -= a - b");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("  x = x - (a - b)", out);
    }
    // A trailing comment defeats the textual split; refuse rather than mangle.
    try std.testing.expectError(error.UnsupportedRefactor, compoundAssignReplacement(allocator, "  n += a + b; // note"));
}

test "delimitersBalanced detects expressions that do not finish on the line" {
    try std.testing.expect(delimitersBalanced("makeUser(1, 2)"));
    try std.testing.expect(delimitersBalanced("payload"));
    try std.testing.expect(delimitersBalanced("{ a: 1 };"));
    // A delimiter inside a string literal does not count toward the balance.
    try std.testing.expect(delimitersBalanced("f(\")\")"));
    // Unbalanced openers (a multiline RHS) and unterminated strings are refused.
    try std.testing.expect(!delimitersBalanced("makeUser("));
    try std.testing.expect(!delimitersBalanced("{"));
    try std.testing.expect(!delimitersBalanced("f(\"unterminated"));
}

// ---------------------------------------------------------------------------
// Confluence: critical pairs over the rewrite rows
// ---------------------------------------------------------------------------

/// The rewrite rows the normalizer can emit. Kept beside the confluence check
/// so a new row that nobody pairs against is visible as a gap rather than
/// silently untested.
pub const rewrite_row_intents = [_]RepairIntent{
    .replace_arrow_with_function,
    .canonicalize_capability_key_alias,
    .replace_compound_assign_with_explicit,
    .replace_export_arrow_with_function,
    .canonicalize_for_of_const,
    .replace_let_with_const,
    .drop_redundant_bool_compare,
};

/// Apply only the refactors of one row kind, to a fixed point.
///
/// The normalizer's own loop applies every enabled row per pass. Restricting to
/// one row is what makes a critical pair observable: it lets the harness drive
/// A-then-B and B-then-A over the same input and compare where they land.
fn normalizeOnlyIntent(
    allocator: std.mem.Allocator,
    source: []const u8,
    virtual_path: []const u8,
    intent: RepairIntent,
) ![]u8 {
    var current = try allocator.dupe(u8, source);
    errdefer allocator.free(current);

    var pass: u32 = 0;
    while (pass < max_normalize_iterations) : (pass += 1) {
        // Run both builders so every enabled row participates in the pair.
        var check = precompile.runCheckOnlyFromSourceWithOptions(allocator, current, virtual_path, .{
            .json_mode = true,
        }) catch break;
        defer check.deinit(allocator);
        var result = Result{ .file = virtual_path };
        defer result.deinit(allocator);
        try buildLineRepairs(allocator, current, check.json_diagnostics.items, &result);
        try buildSpanRepairs(allocator, current, check.json_diagnostics.items, &result);

        var selected: std.ArrayListUnmanaged(Repair) = .empty;
        defer selected.deinit(allocator);
        var seen_lines: std.ArrayListUnmanaged(u32) = .empty;
        defer seen_lines.deinit(allocator);
        for (result.repairs.items) |r| {
            if (r.intent != intent) continue;
            // `applyRefactors` refuses two refactors on one line; take the
            // first and let the next pass pick up the rest.
            if (std.mem.findScalar(u32, seen_lines.items, r.line) != null) continue;
            try seen_lines.append(allocator, r.line);
            try selected.append(allocator, r);
        }
        if (selected.items.len == 0) break;

        const next = applyRepairs(allocator, current, selected.items) catch break;
        allocator.free(current);
        current = next;
    }
    return current;
}

/// Row pairs that are known not to join, with the reason.
///
/// Empty, which is the state D3 requires: it calls a non-joining pair a build
/// failure, and the harness below fails on any pair not listed here. The list
/// exists as the interim step the roadmap allows - record a failure as a
/// fixture when closing it needs a rule change rather than a normalizer fix -
/// and its one entry has been closed.
///
/// That entry was `replace_let_with_const` against
/// `drop_redundant_bool_compare`: rewriting the binding to `const`
/// first disabled the comparison row, so one program had two canonical forms.
/// The cause was a type guard comparing against `idx_boolean` by identity while
/// a `const` binding keeps its literal type; `checkRedundantBoolCompare` now
/// widens first.
///
/// An entry that starts joining also fails the test, so the list can only
/// shrink.
const known_non_joining = [_]struct {
    a: RepairIntent,
    b: RepairIntent,
    why: []const u8,
}{};

fn isKnownNonJoining(a: RepairIntent, b: RepairIntent) bool {
    for (known_non_joining) |pair| {
        if (pair.a == a and pair.b == b) return true;
        if (pair.a == b and pair.b == a) return true;
    }
    return false;
}

test "rewrite rows join in either order" {
    const allocator = std.testing.allocator;

    // Each fixture enables more than one row, which is what makes it a
    // critical pair rather than two independent rewrites. Sources are inline
    // rather than drawn from examples/: the obligation is over the rows, and a
    // corpus file that happens not to trigger a pair proves nothing about it.
    const fixtures = [_]struct { name: []const u8, source: []const u8 }{
        .{
            .name = "let-const beside a compound assign",
            .source =
            \\function handler(req: Request): Response {
            \\  let total = 1;
            \\  total += 2;
            \\  let label = "x";
            \\  return Response.text([label, String(total)].join(""));
            \\}
            \\
            ,
        },
        .{
            .name = "let-const beside a redundant bool compare",
            .source =
            \\function handler(req: Request): Response {
            \\  let ready = true;
            \\  if (ready === true) { return Response.text("a"); }
            \\  return Response.text("b");
            \\}
            \\
            ,
        },
        .{
            .name = "for-of const beside a let-const",
            .source =
            \\function handler(req: Request): Response {
            \\  let out = "";
            \\  for (let item of ["a", "b"]) { out = [out, item].join(""); }
            \\  return Response.text(out);
            \\}
            \\
            ,
        },
        .{
            // The arrow row stands alone: a source that holds a refused arrow
            // fails to parse (ZTS072), so no other row can fire on it until the
            // arrow row has run, and a `let` here would not join in either order.
            .name = "arrow to function",
            .source =
            \\const parse = (x: number): number => x;
            \\function handler(req: Request): Response {
            \\  const a = parse(1);
            \\  const b = parse(2);
            \\  return Response.json({ a: a, b: b });
            \\}
            \\
            ,
        },
        .{
            .name = "export arrow to function",
            .source =
            \\export const load = (id: string): Response => Response.text(id);
            \\function handler(req: Request): Response {
            \\  return load("x");
            \\}
            \\
            ,
        },
        .{
            .name = "capability key alias beside a redundant bool compare",
            .source =
            \\import { env } from "zttp:env";
            \\function handler(req: Request): Response {
            \\  let key = "API_KEY";
            \\  const ready = env(key) !== "";
            \\  if (ready === true) { return Response.text("a"); }
            \\  return Response.text("b");
            \\}
            \\
            ,
        },
    };

    // The floor, asserted before anything the pair loop reports is believed. A
    // row that fires on no fixture is paired over unchanged text against
    // unchanged text: every such pair joins trivially and `non_joining` stays
    // 0, so the count reads as coverage of rows the harness never drove. This
    // is the check that catches it - delete a fixture and the row it carries
    // fails here rather than passing silently.
    for (rewrite_row_intents) |intent| {
        var fired = false;
        for (fixtures) |fixture| {
            const only = try normalizeOnlyIntent(allocator, fixture.source, "conf.ts", intent);
            defer allocator.free(only);
            if (!std.mem.eql(u8, only, fixture.source)) {
                fired = true;
                break;
            }
        }
        if (!fired) {
            std.debug.print("[confluence] no fixture drives {s}\n", .{@tagName(intent)});
            return error.TestFailed;
        }
    }

    var non_joining: usize = 0;
    var matched_known: usize = 0;
    for (fixtures) |fixture| {
        for (rewrite_row_intents, 0..) |a, i| {
            for (rewrite_row_intents[i + 1 ..]) |b| {
                const ab_first = try normalizeOnlyIntent(allocator, fixture.source, "conf.ts", a);
                defer allocator.free(ab_first);
                const ab = try normalizeOnlyIntent(allocator, ab_first, "conf.ts", b);
                defer allocator.free(ab);

                const ba_first = try normalizeOnlyIntent(allocator, fixture.source, "conf.ts", b);
                defer allocator.free(ba_first);
                const ba = try normalizeOnlyIntent(allocator, ba_first, "conf.ts", a);
                defer allocator.free(ba);

                if (!std.mem.eql(u8, ab, ba)) {
                    if (isKnownNonJoining(a, b)) {
                        matched_known += 1;
                        continue;
                    }
                    non_joining += 1;
                    std.debug.print(
                        "[confluence] {s}: {s} then {s} does not join {s} then {s}\n",
                        .{ fixture.name, @tagName(a), @tagName(b), @tagName(b), @tagName(a) },
                    );
                }
            }
        }
    }

    // Reported as a count rather than an assertion on the first mismatch, so a
    // run names every unrecorded non-joining pair at once instead of stopping
    // at the first.
    try std.testing.expectEqual(@as(usize, 0), non_joining);

    // Ratchets the other way too: a recorded pair that starts joining means
    // the entry is stale and should be deleted, the same rule the module
    // boundary and proof-swallow allowlists follow.
    try std.testing.expect(matched_known >= known_non_joining.len);
}

// ---------------------------------------------------------------------------
// Census: the source that the normalizer emits passes the real check
// ---------------------------------------------------------------------------

/// A census member that fails the check today, with the codes it fails with.
/// The census ratchets on these rows: a listed member that passes, or that
/// fails with a code outside its row, fails the census.
const EmittedKnownFailure = struct { name: []const u8, codes: []const []const u8 };

/// Check one emitted source with the real check. Returns the number of
/// problems: a failure not listed, a listed member that passes, or a listed
/// member that fails with a code outside its row. Prints each unlisted failing
/// code and message, so a later unit sees which emitted source uses a refused form.
fn emittedSourceProblems(
    allocator: std.mem.Allocator,
    member: []const u8,
    source: []const u8,
    known: []const EmittedKnownFailure,
) !usize {
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, source, "handler.ts", .{
        .json_mode = true,
    });
    defer check.deinit(allocator);
    if (check.analyzer_error) |err| {
        std.debug.print("[emitted census] {s}: analyzer error {s}\n", .{ member, @errorName(err) });
        return 1;
    }
    var row: ?EmittedKnownFailure = null;
    for (known) |candidate| {
        if (std.mem.eql(u8, candidate.name, member)) row = candidate;
    }
    var failing: usize = 0;
    var problems: usize = 0;
    for (check.json_diagnostics.items) |diag| {
        if (!std.mem.eql(u8, diag.severity, "error") and !std.mem.eql(u8, diag.severity, "warning")) continue;
        failing += 1;
        var listed = false;
        if (row) |r| {
            for (r.codes) |code| {
                if (std.mem.eql(u8, code, diag.code)) listed = true;
            }
        }
        if (!listed) {
            std.debug.print("[emitted census] {s}: {s} {s}: {s}\n", .{ member, diag.code, diag.severity, diag.message });
            problems += 1;
        }
    }
    if (row != null and failing == 0) {
        std.debug.print("[emitted census] {s}: listed as a known failure and now passes\n", .{member});
        problems += 1;
    }
    return problems;
}

/// One census member for each (intent, stage) pair. Stage `rewrite` is the
/// output of the rewrite loop, and stage `printer` is the production output,
/// which adds the layout pass of `zts.printer.print`.
fn emittedMemberName(allocator: std.mem.Allocator, intent: RepairIntent, stage: []const u8) ![]u8 {
    return allocator.print("{s}/{s}", .{ @tagName(intent), stage });
}

test "census: the source that the normalizer emits passes the real check" {
    const allocator = std.testing.allocator;

    // One fixture for each intent that `normalizeSource` applies: six of the
    // `rewrite_row_intents` and the ZTS621 chained ternary. The capability
    // alias row is planned, so `selectValidated` drops it: its census follows.
    // The ZTS612 rewrite is not a member. Its row is planned too, and no output
    // reaches its text: `collectFromSource` builds line repairs only, the
    // normalizer drops the repair, and `applyStatementIntent` refuses it.
    const fixtures = [_]struct { intent: RepairIntent, source: []const u8 }{
        .{ .intent = .replace_let_with_const, .source =
        \\function handler(req: Request): Response {
        \\  let count = 1;
        \\  return Response.json({ count: count });
        \\}
        },
        .{ .intent = .canonicalize_for_of_const, .source =
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  const items = [1, 2];
        \\  for (let item of items) {
        \\    Response.json({ item: item });
        \\  }
        \\  return Response.json({ ok: true });
        \\}
        },
        .{ .intent = .replace_compound_assign_with_explicit, .source =
        \\function handler(req: Request): Response {
        \\  let total = 10;
        \\  total -= 2 + 3;
        \\  return Response.json({ total: total });
        \\}
        },
        .{ .intent = .replace_arrow_with_function, .source =
        \\const parse = (x: number): number => x;
        \\function handler(req: Request): Response {
        \\  const a = parse(1);
        \\  const b = parse(2);
        \\  return Response.json({ a: a, b: b });
        \\}
        },
        .{ .intent = .replace_export_arrow_with_function, .source =
        \\export const load = (id: string): Response => Response.text(id);
        \\function handler(req: Request): Response {
        \\  return load("x");
        \\}
        },
        .{ .intent = .drop_redundant_bool_compare, .source =
        \\function handler(req: Request): Response {
        \\  const ready = true;
        \\  if (ready === true) { return Response.json({ ok: true }); }
        \\  return Response.json({ ok: false });
        \\}
        },
        .{ .intent = .replace_chained_ternary_with_match, .source =
        \\function handler(req: Request): Response {
        \\  const a = req.method === "GET";
        \\  const b = req.method === "POST";
        \\  const status = a ? 200 : b ? 201 : 500;
        \\  return Response.json({ status: status });
        \\}
        },
    };
    const alias_source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Proof<Response, "no_secret_leakage"> {
        \\  let key = "API_KEY";
        \\  const value = env(key);
        \\  if (value === undefined) {
        \\    return Response.text("missing");
        \\  }
        \\  return Response.text("configured");
        \\}
    ;

    // Finding: the exported arrow rewrite emits `export function load(id: string)`,
    // and ZTS061 refuses a raw `string` parameter on an exported function. A
    // non-raw parameter type did not help: the exported helper then gets ZTS611, or
    // the rewrite is not applied at all.
    const known = [_]EmittedKnownFailure{
        .{ .name = "replace_export_arrow_with_function/rewrite", .codes = &.{"ZTS061"} },
        .{ .name = "replace_export_arrow_with_function/printer", .codes = &.{"ZTS061"} },
    };

    var checked: usize = 0;
    var problems: usize = 0;
    for (fixtures) |fixture| {
        inline for (.{ false, true }) |layout| {
            var nr = try normalizeSourceWithOptions(allocator, fixture.source, "handler.ts", .{ .layout = layout });
            defer nr.deinit(allocator);
            const member = try emittedMemberName(allocator, fixture.intent, if (layout) "printer" else "rewrite");
            defer allocator.free(member);

            var applied = false;
            for (nr.rewrite_trace.items) |intent| {
                if (intent == fixture.intent) applied = true;
            }
            if (!applied) {
                std.debug.print("[emitted census] {s}: the fixture did not trigger its rewrite\n", .{member});
                problems += 1;
            }
            problems += try emittedSourceProblems(allocator, member, nr.canonical_source, &known);
            checked += 1;
        }
    }

    // The capability alias: the expert tools show the candidate from
    // `collectFromSource` and apply it through `applyRepairs`.
    {
        var preview = try collectFromSource(allocator, alias_source, "handler.ts");
        defer preview.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), preview.repairs.items.len);
        try std.testing.expectEqual(RepairIntent.canonicalize_capability_key_alias, preview.repairs.items[0].intent);
        const rewritten = try applyRepairs(allocator, alias_source, preview.repairs.items);
        defer allocator.free(rewritten);
        problems += try emittedSourceProblems(allocator, "canonicalize_capability_key_alias/rewrite", rewritten, &known);
        checked += 1;

        var nr = try normalizeSourceWithOptions(allocator, rewritten, "handler.ts", .{});
        defer nr.deinit(allocator);
        problems += try emittedSourceProblems(allocator, "canonicalize_capability_key_alias/printer", nr.canonical_source, &known);
        checked += 1;
    }

    try std.testing.expectEqual(@as(usize, 0), problems);
    try std.testing.expectEqual(@as(usize, 16), checked);
}

test "enclosingBlockStartLine tracks brace nesting and skips strings and comments" {
    const source =
        \\function handler(req: Request): Response {
        \\  let key = "API_KEY";
        \\  if (req.method === "POST") {
        \\    const brace = "{"; // {
        \\    /* { */
        \\    return Response.text(brace);
        \\  }
        \\  return Response.text(key);
        \\}
        \\const top = 1;
    ;
    try std.testing.expectEqual(@as(?u32, 2), enclosingBlockStartLine(source, 8));
    try std.testing.expectEqual(@as(?u32, 4), enclosingBlockStartLine(source, 6));
    try std.testing.expectEqual(@as(?u32, null), enclosingBlockStartLine(source, 10));
}

test "normalizeSourceWithOptions returns null printer_refusal when legacy migration is refused with layout enabled" {
    const source =
        \\nominal UserId = string;
        \\const userIdBrand = "taken";
    ;
    var nr = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{ .layout = true });
    defer nr.deinit(std.testing.allocator);
    try std.testing.expect(!nr.printed);
    try std.testing.expectEqual(@as(?zts.printer.Refusal, null), nr.printer_refusal);
    try std.testing.expect(!nr.fully_canonical);
}

test "migrateLegacyBatch does not refuse modern files with unresolved relative imports" {
    const source =
        \\import { helper } from "./missing.ts";
        \\function handler(req: Request): Response {
        \\  return Response.text(helper());
        \\}
    ;
    var unresolved_reader: NormalizationImportReader = .{ .source = null };
    var nr = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{
        .layout = false,
        .import_reader = unresolved_reader.reader(),
    });
    defer nr.deinit(std.testing.allocator);
    for (nr.residual_diagnostics.items) |diag| {
        try std.testing.expect(!std.mem.eql(u8, diag.message, "legacy syntax migration was refused"));
    }
}

test "migrateLegacyBatch frees migrated buffer and intents on nominal binding collision refusal" {
    const source =
        \\nominal UserId = string;
        \\const nominal = "taken";
        \\function make(): UserId {
        \\  const id: UserId = "u1";
        \\  return id;
        \\}
    ;
    var nr = try normalizeSourceWithOptions(std.testing.allocator, source, "handler.ts", .{ .layout = false });
    defer nr.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(source, nr.canonical_source);
    try std.testing.expect(!nr.fully_canonical);
    try std.testing.expectEqual(@as(?zts.printer.Refusal, null), nr.printer_refusal);
}
