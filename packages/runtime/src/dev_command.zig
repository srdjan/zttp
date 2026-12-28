//! `zttp dev` - the local edit loop. `dev` is the magnet surface (implies
//! --watch --prove). The serve child runs the check before it serves.
//! Dispatch and error-to-exit-code translation stay in dev_cli.main.

const std = @import("std");
const writeAllFd = @import("posix_util.zig").writeAllFd;
const builtin = @import("builtin");

const shared = @import("cli_shared.zig");
const project_config_mod = @import("project_config");
const runtime_cli = @import("runtime_cli.zig");
const cli_paths = @import("cli_paths.zig");
const resolveDeveloperServeBinary = cli_paths.resolveDeveloperServeBinary;

/// Check the serve flags that `dev` forwards to its serve child. `dev` owns
/// `--no-prove`, so the serve parser never sees it. A bad flag prints the same
/// plain message as `zttp serve`, under the `dev` name, and returns
/// `error.InvalidServeFlags`.
fn validateForwardedServeFlags(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var forwarded = std.ArrayList([]const u8).empty;
    defer forwarded.deinit(allocator);
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--no-prove")) continue;
        try forwarded.append(allocator, arg);
    }
    var rejected_option: ?[]const u8 = null;
    runtime_cli.validateServeFlags(allocator, forwarded.items, &rejected_option) catch |err| {
        if (!builtin.is_test) {
            var buf: [256]u8 = undefined;
            std.debug.print("{s}\n", .{runtime_cli.formatFlagFailure(&buf, "dev", err, rejected_option)});
        }
        return error.InvalidServeFlags;
    };
}

/// `dev` without a handler path serves the project entry, so it needs a
/// project. The dispatcher prints the project diagnostic under the `dev` name.
fn requireProjectWithoutPath(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    if (shared.findPositionalPath(argv) != null) return;
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    var project = (try project_config_mod.discover(allocator, io_backend.io(), null)) orelse
        return error.NoProjectConfig;
    project.deinit(allocator);
}

pub fn devCommand(allocator: std.mem.Allocator, program_path: []const u8, argv: []const []const u8) !void {
    try validateForwardedServeFlags(allocator, argv);
    try requireProjectWithoutPath(allocator, argv);

    const serve_binary = try resolveDeveloperServeBinary(allocator, program_path);
    defer allocator.free(serve_binary);

    // `zttp dev` is the magnet surface: it implies `--watch --prove` so the
    // proof HUD lights up on the first save. `--no-prove` opts out of proof
    // verification but still watches; both flags can be passed explicitly to
    // be a no-op (idempotent).
    const user_no_prove = shared.hasFlag(argv, "--no-prove");
    const user_has_watch = shared.hasFlag(argv, "--watch");
    const user_has_prove = shared.hasFlag(argv, "--prove");

    var child_args = std.ArrayList([]const u8).empty;
    defer child_args.deinit(allocator);
    try child_args.append(allocator, serve_binary);
    try child_args.append(allocator, "serve");
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--no-prove")) continue;
        try child_args.append(allocator, arg);
    }
    if (!user_has_watch) try child_args.append(allocator, "--watch");
    if (!user_has_prove and !user_no_prove) try child_args.append(allocator, "--prove");

    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var child = try std.process.spawn(io, .{
        .argv = child_args.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    propagateChildExit(child.wait(io) catch return);
}

/// Mirror the serve child's exit code into the `dev` parent. Without
/// this, a child that `std.process.exit(1)`s (port in use, missing handler,
/// failed server init) leaves the parent returning 0, so callers and CI read
/// a hard failure as success.
fn propagateChildExit(term: std.process.Child.Term) void {
    if (childExitCode(term)) |code| std.process.exit(code);
}

/// Decide the parent exit code for a finished serve child, split out from
/// `propagateChildExit` so it is unit-testable without `std.process.exit`.
/// Non-zero exits and fatal signals propagate. SIGINT remains a clean stop so
/// Ctrl+C keeps its interactive dev behavior.
fn childExitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .exited => |code| if (code != 0) code else null,
        .signal => |signal| if (signal == .INT)
            null
        else
            128 + @as(u8, @intCast(@backingInt(signal))),
        .stopped, .unknown => null,
    };
}

pub fn printDevHelp() !void {
    const help =
        \\zttp dev [options] [handler.ts]
        \\
        \\Start the local edit loop. The command runs the analyzer, then
        \\serves the handler with watch mode enabled. By default it also
        \\proves each change before hot-swapping the running handler.
        \\
        \\Common options:
        \\  -p, --port <PORT>     Port to listen on (default: 3000)
        \\  -h, --host <HOST>     Host to bind to (project default: 127.0.0.1)
        \\  --no-prove            Watch and reload without contract proof gating
        \\  --outbound-http       Enable native outbound HTTP bridge
        \\  --sqlite <FILE>       SQLite database for zttp:sql
        \\  --no-env-check        Skip startup env validation
        \\  --help                Show this help
        \\
        \\If no handler path is passed, the entry in zttp.json is used.
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

test "childExitCode propagates a failed serve child but not a clean stop" {
    // A serve child that std.process.exit(N)s (port in use, missing handler)
    // must surface code N to the dev parent.
    try std.testing.expectEqual(@as(?u8, 1), childExitCode(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(?u8, 2), childExitCode(.{ .exited = 2 }));
    // A clean exit and SIGINT (Ctrl+C of a healthy session) stay 0.
    try std.testing.expectEqual(@as(?u8, null), childExitCode(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(?u8, null), childExitCode(.{ .signal = .INT }));
    // Fatal child-only signals must not make dev report success.
    try std.testing.expectEqual(@as(?u8, 139), childExitCode(.{ .signal = .SEGV }));
    try std.testing.expectEqual(@as(?u8, 134), childExitCode(.{ .signal = .ABRT }));
    try std.testing.expectEqual(@as(?u8, 137), childExitCode(.{ .signal = .KILL }));
}

test "devCommand refuses a bad serve flag before it starts the serve child" {
    const testing = std.testing;
    // The handler path does not exist. InvalidServeFlags proves the flag check ran first.
    const missing = "no-such-dev-handler.ts";
    try testing.expectError(error.InvalidServeFlags, devCommand(testing.allocator, "zttp", &.{ "-p", "abc", missing }));
    try testing.expectError(error.InvalidServeFlags, devCommand(testing.allocator, "zttp", &.{ "-p", "99999", missing }));
    try testing.expectError(error.InvalidServeFlags, devCommand(testing.allocator, "zttp", &.{ missing, "--port" }));
    try testing.expectError(error.InvalidServeFlags, devCommand(testing.allocator, "zttp", &.{ "--bogus", missing }));
}
