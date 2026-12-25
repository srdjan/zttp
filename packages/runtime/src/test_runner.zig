//! Handler Test Runner
//!
//! Runs declarative handler tests defined as JSONL test cases.
//! Leverages the deterministic replay infrastructure: because virtual modules
//! are the ONLY I/O boundary, handlers are pure functions of
//! (Request, VirtualModuleResponses).
//!
//! Test file format (JSONL):
//!   {"type":"test","name":"descriptive name"}
//!   {"type":"request","method":"GET","url":"/path","headers":{},"body":null}
//!   {"type":"io","seq":0,"module":"env","fn":"env","args":["KEY"],"result":"value"}
//!   {"type":"expect","status":200,"body":"{\"ok\":true}","bodyContains":null}
//!
//! Usage:
//!   zig build run -- handler.ts --test tests.jsonl

const std = @import("std");
const builtin = @import("builtin");
const zq = @import("zts");
const RuntimeConfig = @import("runtime_config.zig").RuntimeConfig;
const HandlerInstance = @import("handler_instance.zig").HandlerInstance;
const HttpRequestView = @import("http_types.zig").HttpRequestView;
const HttpHeader = @import("http_types.zig").HttpHeader;
const HttpResponse = @import("http_types.zig").HttpResponse;
const ExecutionSpec = @import("execution_spec.zig").ExecutionSpec;
const CheckedSource = @import("checked_source.zig").CheckedSource;
const ImportSet = @import("checked_source.zig").ImportSet;
const handler_loader = @import("handler_loader.zig");
const runtime_natives = @import("runtime_natives.zig");

const trace = zq.trace;
const parseHeadersFromJson = @import("trace_helpers.zig").parseHeadersFromJson;

const TestAssertions = struct {
    status: ?u16 = null,
    body: ?[]const u8 = null,
    body_contains: ?[]const u8 = null,
    headers_json: ?[]const u8 = null,
};

const TestCase = struct {
    name: []const u8,
    request: ?trace.RequestTrace = null,
    io_calls: []const trace.IoEntry = &.{},
    assertions: TestAssertions = .{},
};

const TestSuite = struct {
    tests: []TestCase,

    fn deinit(self: *TestSuite, allocator: std.mem.Allocator) void {
        for (self.tests) |test_case| allocator.free(test_case.io_calls);
        allocator.free(self.tests);
        self.* = undefined;
    }
};

/// The counts of one suite run. `unchecked` counts a test that ran and had no
/// assertion to check: it proves nothing, so it is not counted as passed.
pub const Summary = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    unchecked: u32 = 0,
    /// The stubs that answered another function, or a call with other
    /// arguments. A warning only: the count changes no result.
    stub_mismatches: u32 = 0,
};

/// Run the suite. A failed test fails the run. A test that checks nothing and
/// reaches a `hole()` is counted as failed, because the handler is not
/// finished. Any other test that checks nothing is unchecked: it is reported
/// and does not fail the run. A suite with no test is an invalid fixture,
/// because a run that checks nothing must not report success.
pub fn run(allocator: std.mem.Allocator, spec: ExecutionSpec) !void {
    const summary = try runSuite(allocator, spec);
    if (summary.unchecked > 0) {
        std.debug.print("{d} unchecked test(s) compared nothing with the response\n", .{summary.unchecked});
    }
    if (summary.failed > 0) return error.TestsFailed;
}

pub fn runSuite(allocator: std.mem.Allocator, spec: ExecutionSpec) !Summary {
    // The suite file, then the handler, then one run for each test.
    const test_path = spec.runtime_config.test_file_path orelse return error.NoTestFile;

    const test_source = readFile(allocator, test_path) catch |err| {
        std.log.err("Failed to read test file '{s}': {}", .{ test_path, err });
        return err;
    };
    defer allocator.free(test_source);

    var suite = parseTestFile(allocator, test_source) catch |err| {
        if (err == error.InvalidTestFixture) {
            std.log.err(
                "Invalid test fixture '{s}'. Expected JSONL test rows or a strict runtime scenario.",
                .{test_path},
            );
        }
        return err;
    };
    defer suite.deinit(allocator);
    const tests = suite.tests;

    if (tests.len == 0) {
        if (!builtin.is_test) std.log.err("No tests found in '{s}'. Add a row such as {{\"type\":\"test\",\"name\":\"...\"}}.", .{test_path});
        return error.InvalidTestFixture;
    }

    const loaded = handler_loader.load(allocator, spec.handler) catch |err| {
        switch (err) {
            error.UnsupportedHandlerSource => std.log.err("Handler tests require a source handler", .{}),
            else => std.log.err("Handler tests failed to load handler: {}", .{err}),
        }
        return err;
    };
    const handler_code = loaded.code;
    const handler_filename = loaded.filename;
    defer allocator.free(handler_code);

    // Set replay_file_path sentinel so HandlerInstance installs replay stubs
    // instead of real virtual module functions.
    var test_config = spec.runtime_config;
    test_config.trace_file_path = null;
    test_config.replay_file_path = "test";
    // Disable arena escape enforcement: each test creates an isolated runtime
    // that is destroyed after the test, so arena objects can't outlive their scope.
    test_config.enforce_arena_escape = false;

    std.debug.print("\nTesting {s} ({d} tests)\n\n", .{ handler_filename, tests.len });

    var passed: u32 = 0;
    var failed: u32 = 0;
    var unchecked: u32 = 0;
    var stub_mismatches: u32 = 0;

    for (tests) |test_case| {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var mismatches = trace.StubMismatches{ .arena = arena_state.allocator() };
        const result = runLoadedHandlerTest(
            allocator,
            test_config,
            loaded,
            &test_case,
            &mismatches,
        );
        if (result.pass and !hasAssertion(&test_case.assertions) and result.hole_reached) {
            // Nothing was compared, and the path ends in an unfilled hole: the
            // handler is not finished, so the test fails.
            failed += 1;
            std.debug.print("  FAIL  {s}\n        reached a hole() and checks nothing\n", .{result.name});
        } else if (result.pass and !hasAssertion(&test_case.assertions)) {
            // The handler ran and nothing was compared: the test claims no check.
            unchecked += 1;
            std.debug.print("  UNCHECKED  {s}\n", .{result.name});
        } else if (result.pass) {
            passed += 1;
            std.debug.print("  PASS  {s}\n", .{result.name});
        } else {
            failed += 1;
            std.debug.print("  FAIL  {s}\n", .{result.name});
            if (result.err) |err| {
                std.debug.print("        error: {}\n", .{err});
            }
            for (result.failures.items) |msg| {
                std.debug.print("        {s}\n", .{msg});
            }
            result.deinitFailures(allocator);
        }
        for (mismatches.items.items) |mismatch| printStubMismatch(mismatch);
        if (mismatches.incomplete) return error.OutOfMemory;
        stub_mismatches += @intCast(mismatches.items.items.len);
    }

    std.debug.print("\nResults: {d} passed, {d} failed, {d} unchecked, {d} total\n", .{
        passed, failed, unchecked, passed + failed + unchecked,
    });

    return .{ .passed = passed, .failed = failed, .unchecked = unchecked, .stub_mismatches = stub_mismatches };
}

fn printStubMismatch(mismatch: trace.StubMismatch) void {
    if (mismatch.args_json) |args_json| {
        std.debug.print("        warning: the handler called {s}.{s} with {s}, but the stub has {s}\n", .{
            mismatch.module, mismatch.func, truncate(args_json, 1000), truncate(mismatch.stub.args_json, 1000),
        });
    } else {
        std.debug.print("        warning: the handler called {s}.{s}, but the next stub is {s}.{s}\n", .{
            mismatch.module, mismatch.func, mismatch.stub.module, mismatch.stub.func,
        });
    }
}

/// Whether a test compares anything with the response.
fn hasAssertion(assertions: *const TestAssertions) bool {
    return assertions.status != null or
        assertions.body != null or
        assertions.body_contains != null or
        assertions.headers_json != null;
}

const TestResult = struct {
    pass: bool,
    name: []const u8,
    failures: std.ArrayList([]const u8),
    err: ?anyerror = null,
    /// The handler reached a `hole()` the author has not filled yet.
    hole_reached: bool = false,

    fn deinitFailures(self: TestResult, allocator: std.mem.Allocator) void {
        for (self.failures.items) |msg| allocator.free(msg);
        var f = self.failures;
        f.deinit(allocator);
    }
};

fn runOneTest(
    allocator: std.mem.Allocator,
    config: RuntimeConfig,
    handler_code: []const u8,
    handler_filename: []const u8,
    test_case: *const TestCase,
) TestResult {
    return runLoadedHandlerTest(allocator, config, .{ .code = handler_code, .filename = handler_filename }, test_case, null);
}

fn runLoadedHandlerTest(
    allocator: std.mem.Allocator,
    config: RuntimeConfig,
    handler: handler_loader.LoadedHandler,
    test_case: *const TestCase,
    mismatches: ?*trace.StubMismatches,
) TestResult {
    var failures: std.ArrayList([]const u8) = .empty;

    const request = test_case.request orelse {
        const msg = allocator.print("no request defined", .{}) catch
            return .{ .pass = false, .name = test_case.name, .failures = failures, .err = error.OutOfMemory };
        failures.append(allocator, msg) catch {
            allocator.free(msg);
            return .{ .pass = false, .name = test_case.name, .failures = failures, .err = error.OutOfMemory };
        };
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = null };
    };

    const rt = HandlerInstance.init(allocator, config) catch |err| {
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = err };
    };
    defer rt.deinit();

    var replay_state = trace.ReplayState{
        .io_calls = test_case.io_calls,
        .cursor = 0,
        .divergences = 0,
        .mismatches = mismatches,
    };
    rt.ctx.setModuleState(
        trace.REPLAY_STATE_SLOT,
        @ptrCast(&replay_state),
        &trace.ReplayState.deinitOpaque,
    );
    defer rt.ctx.module_state[trace.REPLAY_STATE_SLOT] = null;

    handler.loadInto(rt) catch |err| {
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = err };
    };

    var headers_list: std.ArrayListUnmanaged(HttpHeader) = .empty;
    defer headers_list.deinit(allocator);
    // A request sent without its headers is a different request; fail the
    // scenario rather than run it.
    parseHeadersFromJson(allocator, request.headers_json, &headers_list) catch |err| {
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = err };
    };

    // Split req.path and parse req.query exactly as the live server does, via
    // the shared helper every recorded-request consumer uses. Without it,
    // zruntime falls back to the full url for req.path (keeping the "?query"
    // suffix) and a handler reading req.query.* would see an empty object under
    // `serve --test`.
    const target = runtime_natives.parseRequestTarget(allocator, request.url);
    defer target.deinit(allocator);

    // Unescape the request body (shared with the replay runner) so a JSONL body
    // like "{\"title\":\"x\"}" reaches the handler as real JSON rather than the
    // backslash-escaped literal.
    const ub = trace.unescapeBody(allocator, request.body);
    defer if (ub.owned) |owned| allocator.free(owned);

    const request_view: @import("http_types.zig").HttpRequestView = .{
        .method = request.method,
        .url = request.url,
        .path = target.path,
        .query_params = target.params,
        .headers = headers_list,
        .body = ub.slice,
    };
    var response = rt.executeHandler(request_view) catch |err| {
        // A hole is an unfinished path, not a failing one, and the servers
        // answer it with 501. A test asserting that status must see the same
        // thing here, or `zttp test` would contradict `zttp dev` about what a
        // half-written handler does.
        if (err == error.HandlerNotImplemented) {
            var not_implemented: HttpResponse = .{
                .status = 501,
                .headers = .empty,
                .body = "Not Implemented: this path reached a hole() the handler has not filled yet",
                .body_owned = false,
                .body_owner = null,
                .requires_runtime = false,
                .allocator = allocator,
            };
            defer not_implemented.deinit();
            recordChecks(allocator, &not_implemented, &test_case.assertions, &failures) catch |check_err| {
                return .{ .pass = false, .name = test_case.name, .failures = failures, .err = check_err };
            };
            return .{
                .pass = failures.items.len == 0,
                .name = test_case.name,
                .failures = failures,
                .err = null,
                .hole_reached = true,
            };
        }
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = err };
    };
    defer response.deinit();

    recordChecks(allocator, &response, &test_case.assertions, &failures) catch |err| {
        return .{ .pass = false, .name = test_case.name, .failures = failures, .err = err };
    };

    // NOTE (RS1/RS2): serve --test deliberately does NOT fail on
    // replay_state.divergences. The counter conflates real drift (a reordered
    // effectful call) with benign noise - hand-written fixtures whose arg JSON
    // is non-canonical (argsDrifted byte-compares), and pure modules that run
    // for real under --test without consuming their recorded entry. Failing on
    // it here false-positives on legitimate example fixtures. The runner prints
    // a warning for each stub whose function or decoded arguments differ from
    // the call. The strict consumed-all/divergence gate lives only in the
    // replay verifier (replay_runner), which uses recorder-produced capsules.

    return .{
        .pass = failures.items.len == 0,
        .name = test_case.name,
        .failures = failures,
        .err = null,
    };
}

/// Record the response assertions.
/// An error means a failure could not be recorded, so the caller must not read
/// the list as a pass.
fn recordChecks(
    allocator: std.mem.Allocator,
    response: *const HttpResponse,
    assertions: *const TestAssertions,
    failures: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    try checkAssertions(allocator, response, assertions, failures);
}

fn checkAssertions(
    allocator: std.mem.Allocator,
    response: *const HttpResponse,
    assertions: *const TestAssertions,
    failures: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    if (assertions.status) |expected_status| {
        if (response.status != expected_status) {
            const msg = try allocator.print("expected status: {d}, actual status: {d}", .{
                expected_status, response.status,
            });
            errdefer allocator.free(msg);
            try failures.append(allocator, msg);
        }
    }

    if (assertions.body) |expected_body| {
        const unescaped = trace.unescapeJson(allocator, expected_body) catch expected_body;
        defer if (unescaped.ptr != expected_body.ptr) allocator.free(unescaped);

        if (!std.mem.eql(u8, response.body, unescaped)) {
            const msg = try allocator.print("body mismatch:\n        expected: {s}\n        actual:   {s}", .{
                truncate(unescaped, 200), truncate(response.body, 200),
            });
            errdefer allocator.free(msg);
            try failures.append(allocator, msg);
        }
    }

    if (assertions.body_contains) |needle| {
        const unescaped = trace.unescapeJson(allocator, needle) catch needle;
        defer if (unescaped.ptr != needle.ptr) allocator.free(unescaped);

        if (std.mem.find(u8, response.body, unescaped) == null) {
            const msg = try allocator.print("body does not contain: {s}\n        actual body: {s}", .{
                truncate(unescaped, 100), truncate(response.body, 200),
            });
            errdefer allocator.free(msg);
            try failures.append(allocator, msg);
        }
    }

    // Subset match: each expected header must appear in the response
    if (assertions.headers_json) |expected_headers_json| {
        var expected_headers: std.ArrayListUnmanaged(HttpHeader) = .empty;
        defer expected_headers.deinit(allocator);
        try parseHeadersFromJson(allocator, expected_headers_json, &expected_headers);

        for (expected_headers.items) |expected| {
            var found = false;
            for (response.headers.items) |actual| {
                if (std.ascii.eqlIgnoreCase(actual.key, expected.key) and
                    std.mem.eql(u8, actual.value, expected.value))
                {
                    found = true;
                    break;
                }
            }
            if (!found) {
                const msg = try allocator.print("missing header: {s}: {s}", .{
                    expected.key, expected.value,
                });
                errdefer allocator.free(msg);
                try failures.append(allocator, msg);
            }
        }
    }
}

/// At most `max` bytes of `s`, cut at the start of a UTF-8 character.
fn truncate(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

fn appendParsedTest(
    allocator: std.mem.Allocator,
    tests: *std.ArrayList(TestCase),
    current_name: []const u8,
    current_request: ?trace.RequestTrace,
    current_io: *std.ArrayList(trace.IoEntry),
    current_assertions: TestAssertions,
) !void {
    const io_calls = try current_io.toOwnedSlice(allocator);
    errdefer allocator.free(io_calls);
    try tests.append(allocator, .{
        .name = current_name,
        .request = current_request,
        .io_calls = io_calls,
        .assertions = current_assertions,
    });
}

/// Read a `request` or `io` row of a fixture with the trace reader.
fn parseFixtureTraceLine(line: []const u8, line_no: usize) !trace.TraceEntry {
    return trace.parseTraceLine(line) catch |err| switch (err) {
        error.InvalidTraceEntry => {
            if (!builtin.is_test) {
                std.log.err("Invalid test fixture line {d}: integer field out of range", .{line_no});
            }
            return error.InvalidTestFixture;
        },
    };
}

fn parseTestFile(allocator: std.mem.Allocator, source: []const u8) !TestSuite {
    var tests: std.ArrayList(TestCase) = .empty;
    errdefer {
        for (tests.items) |test_case| allocator.free(test_case.io_calls);
        tests.deinit(allocator);
    }

    var current_name: ?[]const u8 = null;
    var current_request: ?trace.RequestTrace = null;
    var current_io: std.ArrayList(trace.IoEntry) = .empty;
    defer current_io.deinit(allocator);
    var current_assertions: TestAssertions = .{};

    var lines = std.mem.splitScalar(u8, source, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        const type_str = trace.findJsonStringValue(trimmed, "\"type\"") orelse {
            if (!builtin.is_test) {
                std.log.err("Invalid test fixture line {d}: missing string field \"type\"", .{line_no});
            }
            return error.InvalidTestFixture;
        };

        if (std.mem.eql(u8, type_str, "test")) {
            if (current_name != null) {
                try appendParsedTest(
                    allocator,
                    &tests,
                    current_name.?,
                    current_request,
                    &current_io,
                    current_assertions,
                );
                current_request = null;
                current_assertions = .{};
            }
            current_name = trace.findJsonStringValue(trimmed, "\"name\"") orelse "unnamed";
        } else if (std.mem.eql(u8, type_str, "request")) {
            current_request = (try parseFixtureTraceLine(trimmed, line_no)).request;
        } else if (std.mem.eql(u8, type_str, "io")) {
            try current_io.append(allocator, (try parseFixtureTraceLine(trimmed, line_no)).io);
        } else if (std.mem.eql(u8, type_str, "expect")) {
            const status_val = trace.findJsonIntValue(trimmed, "\"status\"");
            current_assertions.status = if (status_val) |status|
                @intCast(@max(0, @min(999, status)))
            else
                null;
            current_assertions.body = trace.findJsonStringValue(trimmed, "\"body\"");
            current_assertions.body_contains = trace.findJsonStringValue(trimmed, "\"bodyContains\"");
            current_assertions.headers_json = trace.findJsonObjectValue(trimmed, "\"headers\"");
        } else {
            if (!builtin.is_test) {
                std.log.err("Invalid test fixture line {d}: unknown type \"{s}\"", .{ line_no, type_str });
            }
            return error.InvalidTestFixture;
        }
    }

    if (current_name) |name| {
        try appendParsedTest(
            allocator,
            &tests,
            name,
            current_request,
            &current_io,
            current_assertions,
        );
    }

    return .{ .tests = try tests.toOwnedSlice(allocator) };
}
fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return zq.file_io.readFile(allocator, path, 100 * 1024 * 1024);
}

// ============================================================================
// Tests
// ============================================================================

test "parseTestFile: empty input" {
    var suite = try parseTestFile(std.testing.allocator, "");
    defer suite.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), suite.tests.len);
}

test "parseTestFile: invalid non-empty row fails" {
    try std.testing.expectError(error.InvalidTestFixture, parseTestFile(std.testing.allocator, "not json"));
    try std.testing.expectError(error.InvalidTestFixture, parseTestFile(std.testing.allocator, "{\"type\":\"bogus\"}"));
}

test "parseTestFile: single test with status assertion" {
    const source =
        \\{"type":"test","name":"health check"}
        \\{"type":"request","method":"GET","url":"/health","headers":{},"body":null}
        \\{"type":"expect","status":200}
    ;
    var suite = try parseTestFile(std.testing.allocator, source);
    defer suite.deinit(std.testing.allocator);
    const tests = suite.tests;

    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expectEqualStrings("health check", tests[0].name);
    try std.testing.expectEqualStrings("GET", tests[0].request.?.method);
    try std.testing.expectEqualStrings("/health", tests[0].request.?.url);
    try std.testing.expectEqual(@as(u16, 200), tests[0].assertions.status.?);
}

test "tab-separated fixture assertions still reject a mismatching response" {
    const source =
        "{\"type\":\"test\",\"name\":\"tab assertions\"}\n" ++
        "{\"type\":\"request\",\"method\":\"GET\",\"url\":\"/\"}\n" ++
        "{\"type\":\"expect\",\"status\":\t500,\"body\":\t\"WRONG\",\"bodyContains\":\t\"missing\",\"headers\":\t{\"x-test\":\"required\"}}\n";
    var suite = try parseTestFile(std.testing.allocator, source);
    defer suite.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), suite.tests.len);
    var response = HttpResponse.init(std.testing.allocator);
    defer response.deinit();
    response.body = "ok";
    var failures: std.ArrayList([]const u8) = .empty;
    defer {
        for (failures.items) |message| std.testing.allocator.free(message);
        failures.deinit(std.testing.allocator);
    }
    try checkAssertions(std.testing.allocator, &response, &suite.tests[0].assertions, &failures);
    try std.testing.expectEqual(@as(usize, 4), failures.items.len);
}

test "parseTestFile: io row reads provider fields and refuses an out-of-range seq" {
    var suite = try parseTestFile(std.testing.allocator,
        \\{"type":"test","name":"t"}
        \\{"type":"io","seq":0,"module":"m","fn":"f","args":[],"result":1,"provider_phase":"completed","provider_status":202}
    );
    defer suite.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 202), suite.tests[0].io_calls[0].provider_status);
    try std.testing.expectError(error.InvalidTestFixture, parseTestFile(std.testing.allocator,
        \\{"type":"test","name":"t"}
        \\{"type":"io","seq":-1,"module":"m","fn":"f","args":[],"result":1}
    ));
}

test "parseTestFile: multiple tests" {
    const source =
        \\{"type":"test","name":"first"}
        \\{"type":"request","method":"GET","url":"/a","headers":{},"body":null}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"second"}
        \\{"type":"request","method":"POST","url":"/b","headers":{},"body":null}
        \\{"type":"expect","status":404}
    ;
    var suite = try parseTestFile(std.testing.allocator, source);
    defer suite.deinit(std.testing.allocator);
    const tests = suite.tests;

    try std.testing.expectEqual(@as(usize, 2), tests.len);
    try std.testing.expectEqualStrings("first", tests[0].name);
    try std.testing.expectEqualStrings("second", tests[1].name);
    try std.testing.expectEqual(@as(u16, 404), tests[1].assertions.status.?);
}

test "parseTestFile: test with io stubs" {
    const source =
        \\{"type":"test","name":"with io"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"io","seq":0,"module":"env","fn":"env","args":["KEY"],"result":"val"}
        \\{"type":"io","seq":1,"module":"crypto","fn":"sha256","args":["x"],"result":"abc"}
        \\{"type":"expect","status":200}
    ;
    var suite = try parseTestFile(std.testing.allocator, source);
    defer suite.deinit(std.testing.allocator);
    const tests = suite.tests;

    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expectEqual(@as(usize, 2), tests[0].io_calls.len);
    try std.testing.expectEqualStrings("env", tests[0].io_calls[0].module);
    try std.testing.expectEqualStrings("crypto", tests[0].io_calls[1].module);
}

test "parseTestFile: bodyContains assertion" {
    const source =
        \\{"type":"test","name":"contains"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200,"bodyContains":"hello"}
    ;
    var suite = try parseTestFile(std.testing.allocator, source);
    defer suite.deinit(std.testing.allocator);
    const tests = suite.tests;

    try std.testing.expectEqual(@as(usize, 1), tests.len);
    try std.testing.expectEqualStrings("hello", tests[0].assertions.body_contains.?);
}

test "checkAssertions: status match passes" {
    const assertions = TestAssertions{ .status = 200 };
    var response = HttpResponse.init(std.testing.allocator);
    response.status = 200;
    var failures: std.ArrayList([]const u8) = .empty;
    try checkAssertions(std.testing.allocator, &response, &assertions, &failures);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
}

test "checkAssertions: status mismatch fails" {
    const assertions = TestAssertions{ .status = 404 };
    var response = HttpResponse.init(std.testing.allocator);
    response.status = 200;
    var failures: std.ArrayList([]const u8) = .empty;
    try checkAssertions(std.testing.allocator, &response, &assertions, &failures);
    defer {
        for (failures.items) |msg| std.testing.allocator.free(msg);
        failures.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expect(std.mem.find(u8, failures.items[0], "expected status: 404") != null);
}

test "checkAssertions: bodyContains match passes" {
    const assertions = TestAssertions{ .body_contains = "world" };
    var response = HttpResponse.init(std.testing.allocator);
    response.body = "{\"greeting\":\"hello world\"}";
    var failures: std.ArrayList([]const u8) = .empty;
    try checkAssertions(std.testing.allocator, &response, &assertions, &failures);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
}

test "checkAssertions: bodyContains mismatch fails" {
    const assertions = TestAssertions{ .body_contains = "missing" };
    var response = HttpResponse.init(std.testing.allocator);
    response.body = "{\"greeting\":\"hello\"}";
    var failures: std.ArrayList([]const u8) = .empty;
    try checkAssertions(std.testing.allocator, &response, &assertions, &failures);
    defer {
        for (failures.items) |msg| std.testing.allocator.free(msg);
        failures.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expect(std.mem.find(u8, failures.items[0], "body does not contain") != null);
}

test "runOneTest: request url with query string yields path without query (CLI-1 scaffold)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Handler matches req.path === "/" (mirrors the default `zttp init` basic scaffold).
    const handler_code =
        \\function handler(req: Request): Response {
        \\  if (req.method === "GET" && req.path === "/") {
        \\    return Response.text("Hello,");
        \\  }
        \\  return Response.text("Not Found", { status: 404 });
        \\}
    ;

    // Mirror run(): replay sentinel installs stub modules, arena escape off.
    const config = RuntimeConfig{
        .replay_file_path = "test",
        .enforce_arena_escape = false,
    };

    // The scaffold fixture sends GET /?probe=1; req.path must be "/"
    // and not "/?probe=1", or the handler returns 404.
    const test_case = TestCase{
        .name = "scaffold probe",
        .request = .{
            .method = "GET",
            .url = "/?probe=1",
            .headers_json = "{}",
            .body = null,
        },
        .assertions = .{ .status = 200 },
    };

    const result = runOneTest(allocator, config, handler_code, "<scaffold>", &test_case);
    defer result.deinitFailures(allocator);

    try std.testing.expect(result.err == null);
    try std.testing.expect(result.pass);
}

test "runOneTest: req.query is populated from the url query string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Echo a query param back. Mirrors the weather app, which reads
    // req.query.latitude/longitude. Without query_params plumbed into the test
    // request, req.query would be empty and this would 400.
    const handler_code =
        \\function handler(req: Request): Response {
        \\  const lat = req.query.latitude;
        \\  if (lat === undefined) {
        \\    return Response.text("missing", { status: 400 });
        \\  }
        \\  return Response.text(["lat=", String(lat)].join(""));
        \\}
    ;

    const config = RuntimeConfig{
        .replay_file_path = "test",
        .enforce_arena_escape = false,
    };

    const test_case = TestCase{
        .name = "query echo",
        .request = .{
            .method = "GET",
            .url = "/forecast?latitude=48.85&longitude=2.35",
            .headers_json = "{}",
            .body = null,
        },
        .assertions = .{ .status = 200, .body_contains = "lat=48.85" },
    };

    const result = runOneTest(allocator, config, handler_code, "<query>", &test_case);
    defer result.deinitFailures(allocator);

    try std.testing.expect(result.err == null);
    try std.testing.expect(result.pass);
}

test "checkAssertions: a failure that cannot be recorded is an error, not a pass" {
    // The verdict is `failures.items.len == 0`, so a mismatch whose message
    // could not be allocated must not read as a passing scenario.
    const assertions = TestAssertions{ .status = 404 };
    var response = HttpResponse.init(std.testing.allocator);
    response.status = 200;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        checkAssertions(failing.allocator(), &response, &assertions, &failures),
    );
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
}

test "a test with no assertion is counted as unchecked, not passed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"asserted"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"unasserted"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect"}
        \\{"type":"test","name":"wrong"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":404}
    });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    const summary = try runSuite(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { return Response.text(\"ok\"); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    });
    try std.testing.expectEqual(Summary{ .passed = 1, .failed = 1, .unchecked = 1 }, summary);
}

test "a stub that answers another call is counted, and other JSON text for the same call is not" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"the same values in other text"}
        \\{"type":"request","method":"GET","url":"/x","headers":{},"body":null}
        \\{"type":"io","seq":0,"module":"fetch","fn":"fetch","args":[ "https:\/\/a.test\/\u0078", {"maxResponseBytes":6.0e1,"method":"POST"}],"result":{"status":200}}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"no arguments in the stub"}
        \\{"type":"request","method":"GET","url":"/x","headers":{},"body":null}
        \\{"type":"io","seq":0,"module":"fetch","fn":"fetch","args":[ ],"result":{"status":200}}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"a Dict argument"}
        \\{"type":"request","method":"POST","url":"/x","headers":{},"body":"{\"b\":1,\"a\":[2]}"}
        \\{"type":"io","seq":0,"module":"json","fn":"stringifyJson","args":[{"a":[2],"b":1}],"result":{"ok":true,"value":"x"}}
        \\{"type":"io","seq":1,"module":"fetch","fn":"fetch","result":{"status":200}}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"another method"}
        \\{"type":"request","method":"GET","url":"/x","headers":{},"body":null}
        \\{"type":"io","seq":0,"module":"fetch","fn":"fetch","args":["https://a.test/x",{"method":"PUT","maxResponseBytes":60}],"result":{"status":200}}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"another function"}
        \\{"type":"request","method":"GET","url":"/x","headers":{},"body":null}
        \\{"type":"io","seq":0,"module":"cache","fn":"cacheGet","result":"a"}
        \\{"type":"expect","status":200}
    });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    const summary = try runSuite(allocator, .{
        .handler = .{ .prepared_eval = .{ .code =
        \\import { fetch } from "zttp:fetch";
        \\import { stringifyJson } from "zttp:json";
        \\function handler(req: Request): Response {
        \\  if (req.method === "POST") {
        \\    const body = requestJson(req);
        \\    if (body.ok) {
        \\      const text = stringifyJson(body.value);
        \\    }
        \\  }
        \\  const sent = fetch("https://a.test/x", { method: "POST", maxResponseBytes: 60 });
        \\  return Response.text("ok");
        \\}
        } },
        .runtime_config = .{ .test_file_path = test_path },
    });
    try std.testing.expectEqual(Summary{ .passed = 5, .stub_mismatches = 2 }, summary);
}

test "a run whose unchecked tests reach no hole passes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"asserted"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200}
        \\{"type":"test","name":"unasserted"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect"}
    });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    try run(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { return Response.text(\"ok\"); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    });
}

test "an unchecked test that reaches a hole fails the run" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"unasserted"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect"}
    });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    const spec: ExecutionSpec = .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { return hole(); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    };
    try std.testing.expectEqual(Summary{ .passed = 0, .failed = 1, .unchecked = 0 }, try runSuite(allocator, spec));
    try std.testing.expectError(error.TestsFailed, run(allocator, spec));
}

test "a suite file with no test fails the run" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data = "\n" });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    try std.testing.expectError(error.InvalidTestFixture, run(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { return Response.text(\"ok\"); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    }));
}

test "handler tests run a typed prepared source and refuse a type error in it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"prepared response"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200,"body":"ok"}
    });
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    try run(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { const value: string = \"ok\"; return Response.text(value); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    });
    try std.testing.expectError(error.TestsFailed, run(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { const value: number = \"ok\"; return Response.text(value); }" } },
        .runtime_config = .{ .test_file_path = test_path },
    }));
}

test "handler tests run the entry bytes that the check read, not the file on disk" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_body = "function handler(req: Request): Response { return Response.text(\"old\"); }";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = old_body });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"entry body"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200,"body":"old"}
    });
    const handler_path = try allocator.print(".zig-cache/tmp/{s}/handler.ts", .{tmp.sub_path});
    defer allocator.free(handler_path);
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    var checked = try CheckedSource.adopt(allocator, handler_path, try allocator.dupe(u8, old_body));
    defer checked.deinit(allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "function handler(req: Request): Response { return Response.text(\"new\"); }" });

    try run(allocator, .{
        .handler = .{ .checked_file = &checked },
        .runtime_config = .{ .test_file_path = test_path },
    });
}

test "handler tests build every case from the import bytes that the check read" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const handler_body = "import { word } from \"./dep.ts\"; function handler(req: Request): Response { return Response.text(word()); }";
    const old_dep = "export function word(): string { return \"old\"; }";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = handler_body });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = old_dep });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "suite.jsonl", .data =
        \\{"type":"test","name":"first case"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200,"body":"old"}
        \\{"type":"test","name":"second case"}
        \\{"type":"request","method":"GET","url":"/","headers":{},"body":null}
        \\{"type":"expect","status":200,"body":"old"}
    });
    const handler_path = try allocator.print(".zig-cache/tmp/{s}/handler.ts", .{tmp.sub_path});
    defer allocator.free(handler_path);
    const dep_path = try allocator.print(".zig-cache/tmp/{s}/dep.ts", .{tmp.sub_path});
    defer allocator.free(dep_path);
    const test_path = try allocator.print(".zig-cache/tmp/{s}/suite.jsonl", .{tmp.sub_path});
    defer allocator.free(test_path);
    var checked = try CheckedSource.adopt(allocator, handler_path, try allocator.dupe(u8, handler_body));
    defer checked.deinit(allocator);
    var imports: ImportSet = .{};
    defer imports.deinit(allocator);
    try imports.put(allocator, dep_path, old_dep);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = "export function word(): string { return \"new\"; }" });

    try run(allocator, .{
        .handler = .{ .checked_file = &checked },
        .runtime_config = .{ .test_file_path = test_path, .imports = &imports },
    });
}
