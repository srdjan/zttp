//! Property Violation Diagnostics
//!
//! Aggregates actionable property violations from compile-time analyzers
//! (FaultCoverageChecker, FlowChecker, HandlerVerifier) into a unified list
//! with optional counterexample test case references.
//!
//! Output:
//!   - JSONL file of counterexample tests (runnable via --test)
//!   - Human-readable violations summary for the build output
//!
//! Counterexample tests demonstrate the violation: they configure I/O stubs
//! to place the handler in the violating state and assert the resulting
//! (incorrect) response. The tests PASS on the buggy handler and FAIL
//! once the handler is fixed.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const atom_table = @import("zts-engine").atom_table;
const parser_mod = @import("zts-engine").parser;
const path_gen = @import("path_generator.zig");
const effect_inference = @import("effect_inference.zig");
const fault_cov = @import("fault_coverage.zig");
const flow_checker_mod = @import("flow_checker.zig");
const handler_verifier_mod = @import("handler_verifier.zig");
const handler_function_mod = @import("handler_function.zig");
const handler_contract = @import("zts-contracts").handler_contract;
const json_utils = @import("zts-base").json_utils;

const IrView = ir.IrView;
const GeneratedTest = path_gen.GeneratedTest;

// ---------------------------------------------------------------------------
// Violation types
// ---------------------------------------------------------------------------

pub const ViolationKind = enum {
    /// A critical I/O call (auth/validation) has a failure path that returns 2xx.
    fault_uncovered,
    /// Unvalidated user input reaches a sensitive sink (fetchSync body, Response.html).
    injection_unsafe,
    /// Secret env var data flows to a response body, log, or egress URL.
    secret_leakage,
    /// Credential data (auth token, JWT) flows to a response body, log, or egress call.
    credential_leakage,
    /// result.value accessed without checking result.ok first.
    result_unsafe,
    /// Optional value (string | undefined) used without narrowing.
    optional_unchecked,
};

pub const PropertyViolation = struct {
    kind: ViolationKind,
    /// Human-readable description. Does not own the memory - points into the
    /// source system's diagnostic string (FlowChecker, FaultCoverage, HandlerVerifier).
    /// Exception: when owns_strings is true, message was duped and must be freed.
    message: []const u8,
    /// Suggested fix. May be null. Does not own the memory.
    /// Exception: when owns_strings is true, help was duped and must be freed.
    help: ?[]const u8,
    /// Source file line number (0 = unknown).
    loc_line: u32,
    /// Source file column (0 = unknown).
    loc_col: u32,
    /// When non-null, identifies a GeneratedTest that demonstrates this violation.
    counterexample_name: ?[]const u8, // does not own
    counterexample_index: ?usize,
    /// When true, message and help were duped by the collector and must be freed.
    owns_strings: bool = false,
    /// For result_unsafe: the virtual module specifier that produced the unchecked result.
    /// Used to fill in counterexample_index in a second pass after PathGenerator runs.
    /// Borrowed from module binding registry - always valid.
    source_module: ?[]const u8 = null,
    /// For result_unsafe: the function name that produced the unchecked result.
    source_func: ?[]const u8 = null,
    /// For result_unsafe: when true, the counterexample test's io_stub for source_func
    /// should be overridden to the failure result. Set when PathGenerator has no explicit
    /// failure path (code does not branch on result.ok), requiring a synthetic stub.
    counterexample_force_failure: bool = false,
    /// True when this violation was introduced by the current edit (not pre-existing).
    /// Set by the edit-simulate diff engine; defaults to false for non-diff analysis.
    introduced_by_patch: bool = false,
};

/// Free owned strings in violations that were allocated by collectors.
pub fn deinitViolations(allocator: std.mem.Allocator, violations: []const PropertyViolation) void {
    for (violations) |v| {
        if (v.owns_strings) {
            allocator.free(v.message);
            if (v.help) |h| allocator.free(h);
        }
    }
}

// ---------------------------------------------------------------------------
// Collection helpers
// ---------------------------------------------------------------------------

/// Append violations derived from FaultCoverageChecker diagnostics.
/// The warnings of a critical site are included: a 2xx failure path
/// (`success_on_critical_failure`), a failure path whose status the analysis
/// cannot read (`unknown_status_on_critical_failure`), and a 2xx path that does
/// not read the result (`unread_critical_result`). Upstream diagnostics are
/// information and are not violations.
/// Counterexample tests are looked up by name in `tests`.
/// Caller owns the list items' lifetime (messages are borrowed from `fc_diags`).
pub fn collectFaultViolations(
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(PropertyViolation),
    fc_diags: []const fault_cov.Diagnostic,
    tests: []const GeneratedTest,
) !void {
    for (fc_diags) |diag| {
        if (diag.severity != .warning) continue;
        // One arm for each kind, so a kind added later is a compile error here
        // and not a violation that the filter drops without a word.
        const help: []const u8 = switch (diag.kind) {
            .success_on_critical_failure => "ensure this function's failure path returns a non-2xx status",
            .unknown_status_on_critical_failure => "return the failure response as a Response helper call with a literal non-2xx status",
            .unread_critical_result => "read this function's result before the response, and return a non-2xx status when it failed",
            .success_on_upstream_failure, .unknown_status_on_upstream_failure => continue,
        };

        var cx_name: ?[]const u8 = null;
        var cx_idx: ?usize = null;
        for (tests, 0..) |t, i| {
            if (std.mem.eql(u8, t.name, diag.path_name)) {
                cx_name = t.name;
                cx_idx = i;
                break;
            }
        }

        try violations.append(allocator, .{
            .kind = .fault_uncovered,
            .message = diag.message,
            .help = help,
            .loc_line = 0,
            .loc_col = 0,
            .counterexample_name = cx_name,
            .counterexample_index = cx_idx,
        });
    }
}

/// Append violations derived from FlowChecker diagnostics.
/// Line/column are resolved from `ir_view` via the diagnostic's node index.
/// Flow violations do not have PathGenerator counterexamples because fetchSync
/// and Response sinks are not virtual module calls tracked by PathGenerator.
pub fn collectFlowViolations(
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(PropertyViolation),
    flow_diags: []const flow_checker_mod.Diagnostic,
    ir_view: IrView,
) !void {
    for (flow_diags) |diag| {
        const kind: ViolationKind = switch (diag.kind) {
            .unvalidated_input_in_egress => .injection_unsafe,
            .secret_in_response,
            .secret_in_log,
            .secret_in_egress_url,
            .secret_in_egress_body,
            => .secret_leakage,
            .credential_in_response,
            .credential_in_log,
            .credential_in_egress_url,
            .credential_in_egress_body,
            => .credential_leakage,
        };

        var loc_line: u32 = 0;
        var loc_col: u32 = 0;
        if (ir_view.getLoc(diag.node)) |loc| {
            loc_line = loc.line;
            loc_col = loc.column;
        }

        // Dupe strings: flow messages may be allocated by messageWithReason and
        // freed when the FlowChecker deinits, which happens before JSONL/summary
        // generation. owns_strings = true signals the caller to free them.
        try appendFlowViolation(allocator, violations, kind, diag, loc_line, loc_col);
    }
}

fn appendFlowViolation(
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(PropertyViolation),
    kind: ViolationKind,
    diag: flow_checker_mod.Diagnostic,
    loc_line: u32,
    loc_col: u32,
) !void {
    const message = try allocator.dupe(u8, diag.message);
    errdefer allocator.free(message);
    const help: ?[]const u8 = if (diag.help) |h| try allocator.dupe(u8, h) else null;
    errdefer if (help) |h| allocator.free(h);

    try violations.append(allocator, .{
        .kind = kind,
        .message = message,
        .help = help,
        .loc_line = loc_line,
        .loc_col = loc_col,
        .counterexample_name = null,
        .counterexample_index = null,
        .owns_strings = true,
    });
}

/// Append violations derived from HandlerVerifier diagnostics.
/// Only result_unsafe and optional_unchecked errors are included.
///
/// For result_unsafe violations where the HandlerVerifier recorded source_module/
/// source_func, those are stored on the violation for a later counterexample fill
/// pass. Call fillVerifierCounterexamples() once PathGenerator tests are available.
pub fn collectVerifierViolations(
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(PropertyViolation),
    verifier_diags: []const handler_verifier_mod.Diagnostic,
    ir_view: IrView,
) !void {
    for (verifier_diags) |diag| {
        const kind: ViolationKind = switch (diag.kind) {
            .unchecked_result_value => .result_unsafe,
            .unchecked_optional_use, .unchecked_optional_access => .optional_unchecked,
            else => continue,
        };

        var loc_line: u32 = 0;
        var loc_col: u32 = 0;
        if (ir_view.getLoc(diag.node)) |loc| {
            loc_line = loc.line;
            loc_col = loc.column;
        }

        try violations.append(allocator, .{
            .kind = kind,
            .message = diag.message,
            .help = diag.help,
            .loc_line = loc_line,
            .loc_col = loc_col,
            .counterexample_name = null,
            .counterexample_index = null,
            // A route-root path is not a runnable request to the exported
            // handler. Do not let its module/function pair borrow an unrelated
            // handler path as a counterexample.
            .source_module = if (kind == .result_unsafe and !diag.route_root) diag.source_module else null,
            .source_func = if (kind == .result_unsafe and !diag.route_root) diag.source_func else null,
        });
    }
}

/// Match a PathGenerator stub module name (which may omit the `"zttp:"` prefix,
/// e.g. `"auth"`) against a verifier source_module (e.g. `"zttp:auth"`).
fn moduleMatches(stub_module: []const u8, source_module: []const u8) bool {
    if (std.mem.eql(u8, stub_module, source_module)) return true;
    if (std.mem.startsWith(u8, source_module, "zttp:")) {
        return std.mem.eql(u8, source_module["zttp:".len..], stub_module);
    }
    if (std.mem.startsWith(u8, stub_module, "zttp:")) {
        return std.mem.eql(u8, stub_module["zttp:".len..], source_module);
    }
    return false;
}

/// Second-pass counterexample fill for result_unsafe violations.
/// Call after PathGenerator has run to match violations against io_stubs.
/// Sets counterexample_name/index in place.
///
/// Two passes:
///   1. Exact match: test has source_func io_stub with "ok":false.
///   2. Synthetic fallback: test calls source_func with any result. Sets
///      counterexample_force_failure so writeViolationsJsonl overrides the stub
///      to the failure result. Handles handlers that access result.value directly
///      without branching on result.ok.
///
/// Safe to call with an empty tests slice (no-op).
pub fn fillVerifierCounterexamples(
    violations: []PropertyViolation,
    tests: []const GeneratedTest,
) void {
    if (tests.len == 0) return;
    for (violations) |*v| {
        if (v.kind != .result_unsafe) continue;
        if (v.counterexample_index != null) continue; // already matched
        const src_mod = v.source_module orelse continue;
        const src_fn = v.source_func orelse continue;

        // Pass 1: find a test that already has the failure result.
        outer: for (tests, 0..) |t, i| {
            for (t.io_stubs.items) |stub| {
                // PathGenerator stubs use short module names (e.g. "auth"),
                // while the verifier stores the full specifier ("zttp:auth").
                const mod_match = moduleMatches(stub.module, src_mod);
                // TODO(v0.1): Substring heuristic for matching failure results.
                // Replace with structured JSON field comparison once stub result
                // types are promoted to typed structs.
                if (mod_match and
                    std.mem.eql(u8, stub.func, src_fn) and
                    std.mem.find(u8, stub.result_json, "\"ok\":false") != null)
                {
                    v.counterexample_name = t.name;
                    v.counterexample_index = i;
                    break :outer;
                }
            }
        }
        if (v.counterexample_index != null) continue;

        // Pass 2: find any test that calls the function (even with success result).
        // The handler never branches on result.ok so PathGenerator produces no failure
        // path. We synthesize the failure by overriding the stub in the output.
        outer2: for (tests, 0..) |t, i| {
            for (t.io_stubs.items) |stub| {
                const mod_match = moduleMatches(stub.module, src_mod);
                if (mod_match and std.mem.eql(u8, stub.func, src_fn)) {
                    v.counterexample_name = t.name;
                    v.counterexample_index = i;
                    v.counterexample_force_failure = true;
                    break :outer2;
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// JSONL export
// ---------------------------------------------------------------------------

/// Write counterexample test cases for violations that reference a GeneratedTest.
/// Format matches the declarative test runner (test_runner.zig) and is runnable
/// via `zig build run -- handler.ts --test handler.violations.jsonl`.
///
/// Test names are prefixed with violation kind and index for self-documentation.
/// Expected status reflects the INCORRECT status the buggy handler currently
/// returns: tests pass on the buggy handler, fail after the fix.
pub fn writeViolationsJsonl(
    writer: anytype,
    allocator: std.mem.Allocator,
    violations: []const PropertyViolation,
    tests: []const GeneratedTest,
) !void {
    var emitted: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer emitted.deinit(allocator);

    for (violations, 0..) |v, vi| {
        const cx_idx = v.counterexample_index orelse continue;
        if (cx_idx >= tests.len) continue;

        // Deduplicate exact matches. Synthetic failures (force_failure) are based on
        // a success-path test but override one stub - they produce unique content.
        if (!v.counterexample_force_failure) {
            const gop = try emitted.getOrPut(allocator, cx_idx);
            if (gop.found_existing) continue;
        }

        const test_case = tests[cx_idx];

        // Test header with descriptive name
        try writer.writeAll("{\"type\":\"test\",\"name\":\"");
        try writer.writeAll(violationKindTag(v.kind));
        try writer.writeByte('-');
        try writer.print("{d}", .{vi});
        try writer.writeAll(": ");
        try json_utils.writeJsonStringContent(writer, v.message);
        try writer.writeAll("\"}\n");

        // Request
        try writer.writeAll("{\"type\":\"request\",\"method\":");
        try handler_contract.writeJsonString(writer, test_case.method);
        try writer.writeAll(",\"url\":");
        try handler_contract.writeJsonString(writer, test_case.url);
        if (test_case.has_auth_header) {
            try writer.writeAll(",\"headers\":{\"authorization\":\"Bearer test-token\"},\"body\":null}\n");
        } else {
            try writer.writeAll(",\"headers\":{},\"body\":null}\n");
        }

        // IO stubs. For synthetic failure counterexamples, override the target
        // function's result to the failure value so the test demonstrates the bug.
        for (test_case.io_stubs.items) |stub| {
            const mod_match = if (v.source_module) |sm| moduleMatches(stub.module, sm) else true;
            const is_override = v.counterexample_force_failure and
                mod_match and
                (if (v.source_func) |sf| std.mem.eql(u8, stub.func, sf) else false);
            const result_json = if (is_override) "{\"ok\":false,\"error\":\"test-error\"}" else stub.result_json;
            try writer.print("{{\"type\":\"io\",\"seq\":{d},\"module\":", .{stub.seq});
            try handler_contract.writeJsonString(writer, stub.module);
            try writer.writeAll(",\"fn\":");
            try handler_contract.writeJsonString(writer, stub.func);
            try writer.print(",\"result\":{s}}}\n", .{result_json});
        }

        // Expected response (the incorrect status the buggy handler returns)
        // An unknown status writes no status key: the counterexample then shows
        // the path and the forced failure stub, and claims no status.
        switch (test_case.expected_status) {
            .known => |status| try writer.print("{{\"type\":\"expect\",\"status\":{d}}}\n", .{status}),
            .unknown => try writer.writeAll("{\"type\":\"expect\"}\n"),
        }
    }
}

fn violationKindTag(kind: ViolationKind) []const u8 {
    return switch (kind) {
        .fault_uncovered => "fault-uncovered",
        .injection_unsafe => "injection-unsafe",
        .secret_leakage => "secret-leakage",
        .credential_leakage => "credential-leakage",
        .result_unsafe => "result-unsafe",
        .optional_unchecked => "optional-unchecked",
    };
}

// ---------------------------------------------------------------------------
// Build output formatting
// ---------------------------------------------------------------------------

/// Print a violations summary appended to the build output after the property
/// table. Includes fix suggestions and counterexample references.
pub fn formatViolationsSummary(
    writer: anytype,
    violations: []const PropertyViolation,
    handler_filename: []const u8,
    violations_jsonl_path: ?[]const u8,
) !void {
    if (violations.len == 0) return;

    try writer.print("\nVIOLATIONS ({d})\n", .{violations.len});
    try writer.writeAll(&@as([60:0]u8, @splat('=')) ++ "\n");

    for (violations) |v| {
        try writer.print("  {s}", .{violationLabel(v.kind)});
        if (v.loc_line > 0) {
            try writer.print("  {s}:{d}", .{ handler_filename, v.loc_line });
        }
        try writer.writeByte('\n');
        try writer.print("    {s}\n", .{v.message});
        if (v.help) |help| {
            try writer.print("    Fix: {s}\n", .{help});
        }
        if (v.counterexample_name) |cx_name| {
            try writer.print("    Counterexample: \"{s}\"", .{cx_name});
            if (violations_jsonl_path) |path| {
                try writer.print(" (see {s})", .{path});
            }
            try writer.writeByte('\n');
        }
        try writer.writeByte('\n');
    }

    if (violations_jsonl_path) |path| {
        const with_cx = countWithCounterexamples(violations);
        if (with_cx > 0) {
            try writer.print(
                "  {d} counterexample test(s) written to {s}\n",
                .{ with_cx, path },
            );
            try writer.writeAll("  These tests PASS on the buggy handler and FAIL once fixed.\n");
        }
    }
}

fn violationLabel(kind: ViolationKind) []const u8 {
    return switch (kind) {
        .fault_uncovered => "FAULT COVERAGE GAP",
        .injection_unsafe => "INJECTION RISK",
        .secret_leakage => "SECRET LEAKAGE",
        .credential_leakage => "CREDENTIAL LEAKAGE",
        .result_unsafe => "RESULT UNSAFE",
        .optional_unchecked => "OPTIONAL UNCHECKED",
    };
}

fn countWithCounterexamples(violations: []const PropertyViolation) usize {
    var count: usize = 0;
    for (violations) |v| {
        if (v.counterexample_index != null) count += 1;
    }
    return count;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "empty violations - no output" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const violations: []const PropertyViolation = &.{};
    try formatViolationsSummary(&aw.writer, violations, "handler.ts", null);
    buf = aw.toArrayList();
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);
}

test "formatViolationsSummary includes path when provided" {
    const allocator = std.testing.allocator;

    const violation = PropertyViolation{
        .kind = .fault_uncovered,
        .message = "handler returns 2xx when auth fails",
        .help = "return 401 on failure",
        .loc_line = 0,
        .loc_col = 0,
        .counterexample_name = "path 1 !result.ok",
        .counterexample_index = 0,
    };
    const violations = [_]PropertyViolation{violation};

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    try formatViolationsSummary(&aw.writer, &violations, "handler.ts", "handler.violations.jsonl");
    buf = aw.toArrayList();

    try std.testing.expect(std.mem.find(u8, buf.items, "FAULT COVERAGE GAP") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "(see handler.violations.jsonl)") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "1 counterexample test(s) written to handler.violations.jsonl") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "PASS on the buggy handler") != null);
}

test "collectFaultViolations keeps an unknown-status warning and drops upstream information" {
    const allocator = std.testing.allocator;
    const diags = [_]fault_cov.Diagnostic{
        .{
            .severity = .warning,
            .kind = .unknown_status_on_critical_failure,
            .func_name = "jwtVerify",
            .module_name = "zttp:auth",
            .path_name = "p",
            .status = .unknown,
            .message = "the failure path returns a status the analysis cannot read",
        },
        .{
            .severity = .info,
            .kind = .unknown_status_on_upstream_failure,
            .func_name = "fetchSync",
            .module_name = "zttp:fetch",
            .path_name = "q",
            .status = .unknown,
            .message = "the failure path returns a status the analysis cannot read",
        },
    };
    var violations: std.ArrayList(PropertyViolation) = .empty;
    defer violations.deinit(allocator);
    try collectFaultViolations(allocator, &violations, &diags, &.{});
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings(
        "the failure path returns a status the analysis cannot read",
        violations.items[0].message,
    );
}

test "fault violation with counterexample emits JSONL" {
    const allocator = std.testing.allocator;

    var stubs: std.ArrayList(path_gen.IoStub) = .empty;
    defer stubs.deinit(allocator);
    try stubs.append(allocator, .{
        .seq = 0,
        .module = "zttp:auth",
        .func = "jwtVerify",
        .result_json = "{\"ok\":false,\"error\":\"test-error\"}",
    });
    const test_case = GeneratedTest{
        .name = try allocator.dupe(u8, "path 1 POST /api jwtVerify !result.ok"),
        .method = "POST",
        .url = "/api",
        .has_auth_header = true,
        .expected_status = .{ .known = 200 },
        .io_stubs = stubs,
    };
    defer allocator.free(test_case.name);

    const tests = [_]GeneratedTest{test_case};

    const fc_diag = fault_cov.Diagnostic{
        .severity = .warning,
        .kind = .success_on_critical_failure,
        .func_name = "jwtVerify",
        .module_name = "zttp:auth",
        .path_name = "path 1 POST /api jwtVerify !result.ok",
        .status = .{ .known = 200 },
        .message = "handler returns 2xx when auth/validation fails",
    };
    const fc_diags = [_]fault_cov.Diagnostic{fc_diag};

    var violations: std.ArrayList(PropertyViolation) = .empty;
    defer violations.deinit(allocator);
    try collectFaultViolations(allocator, &violations, &fc_diags, &tests);

    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqual(ViolationKind.fault_uncovered, violations.items[0].kind);
    try std.testing.expectEqualStrings(
        "path 1 POST /api jwtVerify !result.ok",
        violations.items[0].counterexample_name.?,
    );
    try std.testing.expectEqual(@as(usize, 0), violations.items[0].counterexample_index.?);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    try writeViolationsJsonl(&aw.writer, allocator, violations.items, &tests);
    buf = aw.toArrayList();

    try std.testing.expect(buf.items.len > 0);
    try std.testing.expect(std.mem.find(u8, buf.items, "fault-uncovered-0") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "\"POST\"") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "jwtVerify") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "\"status\":200") != null);
}

test "fillVerifierCounterexamples synthetic fallback when no failure path exists" {
    // Handler calls jwtVerify but never branches on result.ok - PathGenerator
    // generates only a success-path test. Pass 2 must synthesize the failure.
    const allocator = std.testing.allocator;

    var stubs: std.ArrayList(path_gen.IoStub) = .empty;
    defer stubs.deinit(allocator);
    try stubs.append(allocator, .{
        .seq = 0,
        .module = "auth",
        .func = "jwtVerify",
        .result_json = "{\"ok\":true,\"value\":{}}",
    });
    const test_case = GeneratedTest{
        .name = try allocator.dupe(u8, "path 1 GET /"),
        .method = "GET",
        .url = "/",
        .has_auth_header = false,
        .expected_status = .{ .known = 200 },
        .io_stubs = stubs,
    };
    defer allocator.free(test_case.name);

    const tests = [_]GeneratedTest{test_case};

    var violations: std.ArrayList(PropertyViolation) = .empty;
    defer violations.deinit(allocator);
    try violations.append(allocator, .{
        .kind = .result_unsafe,
        .message = "result.value accessed without checking result.ok first",
        .help = null,
        .loc_line = 5,
        .loc_col = 10,
        .counterexample_name = null,
        .counterexample_index = null,
        .source_module = "zttp:auth",
        .source_func = "jwtVerify",
    });

    fillVerifierCounterexamples(violations.items, &tests);

    // Pass 2 should have matched via the success-path stub and set force_failure.
    try std.testing.expectEqual(@as(?usize, 0), violations.items[0].counterexample_index);
    try std.testing.expect(violations.items[0].counterexample_force_failure);

    // writeViolationsJsonl must emit the stub with the overridden failure result.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    try writeViolationsJsonl(&aw.writer, allocator, violations.items, &tests);
    buf = aw.toArrayList();

    try std.testing.expect(std.mem.find(u8, buf.items, "result-unsafe-0") != null);
    try std.testing.expect(std.mem.find(u8, buf.items, "\"ok\":false") != null);
    // Original success result must not appear
    try std.testing.expect(std.mem.find(u8, buf.items, "\"ok\":true") == null);
}

test "routed Result violation cannot borrow a handler counterexample" {
    const allocator = std.testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const routed = jwtVerify("route-token", "secret");
        \\  return Response.json(routed.value);
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const own = jwtVerify("handler-token", "secret");
        \\  if (!own.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;

    var verifier = handler_verifier_mod.HandlerVerifier.init(
        allocator,
        ir_view,
        &atoms,
        null,
        null,
    );
    defer verifier.deinit();
    _ = try verifier.verify(handler_fn);

    var saw_routed_result = false;
    for (verifier.getDiagnostics()) |diag| {
        if (diag.kind == .unchecked_result_value) {
            try std.testing.expect(diag.route_root);
            saw_routed_result = true;
        }
    }
    try std.testing.expect(saw_routed_result);

    var violations: std.ArrayList(PropertyViolation) = .empty;
    defer violations.deinit(allocator);
    try collectVerifierViolations(allocator, &violations, verifier.getDiagnostics(), ir_view);

    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var generator = path_gen.PathGenerator.init(
        allocator,
        ir_view,
        &atoms,
        .{ .complete = &effect_facts },
    );
    defer generator.deinit();
    try generator.generate(handler_fn);
    fillVerifierCounterexamples(violations.items, generator.getHandlerTests());

    var saw_result_violation = false;
    for (violations.items) |violation| {
        if (violation.kind != .result_unsafe) continue;
        try std.testing.expect(violation.source_module == null);
        try std.testing.expect(violation.source_func == null);
        try std.testing.expect(violation.counterexample_index == null);
        saw_result_violation = true;
    }
    try std.testing.expect(saw_result_violation);
}

test "writeJsonStringContent escapes C0 control bytes" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);

    try json_utils.writeJsonStringContent(&aw.writer, "a\x01b\x1fc");
    buf = aw.toArrayList();

    try std.testing.expectEqualStrings("a\\u0001b\\u001fc", buf.items);
}

test "fillVerifierCounterexamples matches module names strictly and override respects module" {
    const allocator = std.testing.allocator;

    var stubs: std.ArrayList(path_gen.IoStub) = .empty;
    defer stubs.deinit(allocator);
    try stubs.append(allocator, .{
        .seq = 0,
        .module = "cache",
        .func = "get",
        .result_json = "{\"ok\":true,\"value\":\"cached\"}",
    });
    try stubs.append(allocator, .{
        .seq = 1,
        .module = "kv",
        .func = "get",
        .result_json = "{\"ok\":true,\"value\":\"kv-val\"}",
    });
    const test_case = GeneratedTest{
        .name = try allocator.dupe(u8, "path 1 GET /"),
        .method = "GET\"X",
        .url = "/",
        .has_auth_header = false,
        .expected_status = .{ .known = 200 },
        .io_stubs = stubs,
    };
    defer allocator.free(test_case.name);
    const tests = [_]GeneratedTest{test_case};

    // Non-matching suffix ("zttp:oauth" vs "auth", or empty stub) must not match.
    try std.testing.expect(!moduleMatches("auth", "zttp:oauth"));
    try std.testing.expect(!moduleMatches("", "zttp:auth"));
    try std.testing.expect(moduleMatches("auth", "zttp:auth"));
    try std.testing.expect(moduleMatches("zttp:auth", "auth"));
    try std.testing.expect(moduleMatches("zttp:auth", "zttp:auth"));

    var violations = [_]PropertyViolation{.{
        .kind = .result_unsafe,
        .message = "unchecked kv.get",
        .help = null,
        .loc_line = 3,
        .loc_col = 1,
        .counterexample_name = null,
        .counterexample_index = null,
        .source_module = "zttp:kv",
        .source_func = "get",
    }};

    fillVerifierCounterexamples(&violations, &tests);
    try std.testing.expectEqual(@as(?usize, 0), violations[0].counterexample_index);
    try std.testing.expect(violations[0].counterexample_force_failure);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeViolationsJsonl(&aw.writer, allocator, &violations, &tests);
    const out = aw.written();

    // Method must be JSON-escaped.
    try std.testing.expect(std.mem.find(u8, out, "\"method\":\"GET\\\"X\"") != null);
    // cache.get must remain ok:true while kv.get is overridden to ok:false.
    try std.testing.expect(std.mem.find(u8, out, "\"module\":\"cache\",\"fn\":\"get\",\"result\":{\"ok\":true,\"value\":\"cached\"}") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"module\":\"kv\",\"fn\":\"get\",\"result\":{\"ok\":false,\"error\":\"test-error\"}") != null);
}

test "collectFaultViolations propagates OutOfMemory" {
    const diags = [_]fault_cov.Diagnostic{.{
        .severity = .warning,
        .kind = .success_on_critical_failure,
        .func_name = "jwtVerify",
        .module_name = "zttp:auth",
        .path_name = "p",
        .status = .{ .known = 200 },
        .message = "handler returns 2xx when auth fails",
    }};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var violations: std.ArrayList(PropertyViolation) = .empty;
    defer violations.deinit(failing.allocator());
    try std.testing.expectError(
        error.OutOfMemory,
        collectFaultViolations(failing.allocator(), &violations, &diags, &.{}),
    );
}
