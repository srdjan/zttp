//! Test-only. Bytecode that was compiled without the checker, for tests that reach a runtime
//! guard only through source that `zttp check` refuses. The load path of `HandlerInstance`
//! refuses such a source, so a test compiles it here and loads the bytes through the
//! bytecode path that production uses.

const std = @import("std");
const HandlerInstance = @import("handler_instance.zig").HandlerInstance;

/// Each test names the error codes that make the bypass necessary. When the check reports a
/// different set, the helper prints the actual set and returns `error.UnexpectedCheckCodes`.
/// A source that the check accepts therefore cannot use the bypass. The caller owns the bytes.
/// The name `handler.ts` is a file name because the check refuses a virtual path (ZTS052).
pub fn uncheckedBytecodeForTest(
    allocator: std.mem.Allocator,
    code: []const u8,
    expected_codes: []const []const u8,
) ![]u8 {
    try expectCheckCodes(allocator, code, expected_codes);
    // Module init allocates outside the request arena, so the throwaway runtime lives in an arena.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const rt = try HandlerInstance.init(arena_state.allocator(), .{});
    defer rt.deinit();
    return rt.compileUncheckedForTest(code, allocator);
}

/// Load `code` into `rt` through the bytecode load path, as `uncheckedBytecodeForTest` compiles it.
pub fn loadUncheckedForTest(rt: *HandlerInstance, code: []const u8, expected_codes: []const []const u8) !void {
    const bytes = try uncheckedBytecodeForTest(std.testing.allocator, code, expected_codes);
    defer std.testing.allocator.free(bytes);
    try rt.loadFromCachedBytecode(bytes);
}

fn expectCheckCodes(allocator: std.mem.Allocator, code: []const u8, expected_codes: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var result = try @import("zts_cli").precompile.runCheckOnlyFromSourceWithOptions(arena, code, "handler.ts", .{ .json_mode = true });
    defer result.deinit(arena);

    var actual: std.ArrayList([]const u8) = .empty;
    if (result.analyzer_error) |err| try actual.append(arena, try std.fmt.allocPrint(arena, "analyzer:{s}", .{@errorName(err)}));
    for (result.json_diagnostics.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.severity, "error")) continue;
        try addUnique(arena, &actual, diagnostic.code);
    }

    // An empty set means the check accepts the source, so the source needs no bypass.
    if (actual.items.len > 0 and sameSet(actual.items, expected_codes)) return;
    std.debug.print("unchecked bytecode: the check reported", .{});
    for (actual.items) |actual_code| std.debug.print(" {s}", .{actual_code});
    std.debug.print(", the test expected", .{});
    for (expected_codes) |expected_code| std.debug.print(" {s}", .{expected_code});
    std.debug.print("\n", .{});
    return error.UnexpectedCheckCodes;
}

fn addUnique(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), item: []const u8) !void {
    if (contains(list.items, item)) return;
    try list.append(arena, item);
}

fn contains(items: []const []const u8, item: []const u8) bool {
    for (items) |candidate| if (std.mem.eql(u8, candidate, item)) return true;
    return false;
}

fn sameSet(actual: []const []const u8, expected: []const []const u8) bool {
    for (actual) |item| if (!contains(expected, item)) return false;
    for (expected) |item| if (!contains(actual, item)) return false;
    return true;
}

test "a source that the check accepts cannot use the unchecked bytecode bypass" {
    const accepted =
        \\function handler(req: Request): Response {
        \\  return Response.text("ok");
        \\}
    ;
    try std.testing.expectError(
        error.UnexpectedCheckCodes,
        uncheckedBytecodeForTest(std.testing.allocator, accepted, &.{}),
    );
}

test "a refused source cannot use the unchecked bytecode bypass with a wrong code list" {
    // The check reports ZTS601 and ZTS600; the test names only ZTS601.
    try std.testing.expectError(
        error.UnexpectedCheckCodes,
        uncheckedBytecodeForTest(std.testing.allocator, "function handler(req) { const x = 1; return x(); }", &.{"ZTS601"}),
    );
    // The check reports only ZTS601; the test also names ZTS600.
    try std.testing.expectError(
        error.UnexpectedCheckCodes,
        uncheckedBytecodeForTest(std.testing.allocator, "function handler(req) { return 42; }", &.{ "ZTS601", "ZTS600" }),
    );
}
