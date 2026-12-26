//! The process, temporary-directory, table, and entry-point plumbing of the two
//! mutant runners.

const std = @import("std");

/// The body of a runner's `main`. A failed gate and a usage error have already
/// printed their reason.
pub fn runMain(comptime gate: []const u8, init: std.process.Init, comptime run: anytype) void {
    run(init) catch |err| {
        if (err != error.GateFailed and err != error.InvalidArguments) {
            std.debug.print(gate ++ ": {s}\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

/// Creates a new directory under `TMPDIR` that only this user can read.
pub fn createPrivateTemp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    comptime prefix: []const u8,
) ![]u8 {
    const temp_root = environ.get("TMPDIR") orelse "/tmp";
    const stamp: u64 = @intCast(std.Io.Clock.real.now(io).toNanoseconds());
    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        const name = try allocator.print(prefix ++ "-{x}-{d}", .{ stamp, attempt });
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ temp_root, name });
        std.Io.Dir.cwd().createDir(io, path, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => {
                allocator.free(path);
                return err;
            },
        };
        return path;
    }
    return error.CouldNotCreateTemporaryDirectory;
}

/// Reads one mutant file at run time. `noun` names it in the parse message.
pub fn loadZon(
    comptime T: type,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    comptime gate: []const u8,
    comptime noun: []const u8,
) !T {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(16 * 1024 * 1024), .of(u8), 0) catch |err| {
        std.debug.print(gate ++ ": cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diag }) catch |err| {
        if (err == error.ParseZon) std.debug.print(gate ++ ": {s} is not a valid " ++ noun ++ ":\n{f}", .{ path, diag.fmt(path) });
        return err;
    };
}

/// Runs `argv` in `cwd` under one wall-time limit that holds through process
/// exit. A child that is still running at the limit is killed, and the result
/// is `error.Timeout`. `std.process.run` applies its timeout to each read and
/// waits for exit with no limit.
pub fn runBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    limit: std.Io.Timeout,
    output_limit: usize,
) !std.process.RunResult {
    const deadline = limit.toDeadline(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    while (multi_reader.fill(64, deadline)) |_| {
        for (0..2) |stream| {
            if (multi_reader.reader(stream).buffered().len > output_limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    // The streams can close before the child exits, so the wait races the
    // limit. A canceled wait would release the child without killing it.
    const Race = union(enum) {
        exit: std.process.Child.WaitError!std.process.Child.Term,
        limit: std.Io.Cancelable!void,
    };
    var race_buffer: [2]Race = undefined;
    var race: std.Io.Select(Race) = .init(io, &race_buffer);
    defer race.cancelDiscard();
    const pid = child.id.?;
    try race.concurrent(.limit, std.Io.Timeout.sleep, .{ deadline, io });
    try race.concurrent(.exit, std.process.Child.wait, .{ &child, io });
    const term = switch (try race.await()) {
        .exit => |exit| try exit,
        .limit => {
            // Killing the child ends the wait, which reaps it.
            std.posix.kill(pid, .KILL) catch {};
            _ = try race.await();
            return error.Timeout;
        },
    };

    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer allocator.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    return .{ .stdout = stdout, .stderr = stderr, .term = term };
}

const test_limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } };
const test_output_limit = 64 * 1024;

/// The child writes its pid to `pid` in its working directory. After the run,
/// that process must be gone: killed and reaped, not left running or a zombie.
fn expectChildGone(dir: std.Io.Dir) !void {
    var buf: [32]u8 = undefined;
    const text = try dir.readFile(std.testing.io, "pid", &buf);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "runBounded ends a child with periodic output at the limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const started = std.Io.Clock.awake.now(io);
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo $$ > pid; while :; do echo x; sleep 0.05; done" };
    try std.testing.expectError(error.Timeout, runBounded(std.testing.allocator, io, argv, .{ .dir = tmp.dir }, test_limit, test_output_limit));
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try expectChildGone(tmp.dir);
}

test "runBounded ends a child that closes its streams before it exits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const started = std.Io.Clock.awake.now(io);
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo $$ > pid; exec >&- 2>&-; exec sleep 30" };
    try std.testing.expectError(error.Timeout, runBounded(std.testing.allocator, io, argv, .{ .dir = tmp.dir }, test_limit, test_output_limit));
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try expectChildGone(tmp.dir);
}

test "runBounded returns the output and status of a child that ends in time" {
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" };
    const result = try runBounded(std.testing.allocator, std.testing.io, argv, .inherit, test_limit, test_output_limit);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("out\n", result.stdout);
    try std.testing.expectEqualStrings("err\n", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, result.term);
}
