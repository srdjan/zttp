//! The Git listing and the body read that the native gates share.

const std = @import("std");

const max_body_bytes = 16 * 1024 * 1024;

/// `git ls-files -z <args>` in `cwd`: the NUL-separated listing as Git wrote it.
pub fn listing(
    io: std.Io,
    allocator: std.mem.Allocator,
    cwd: std.process.Child.Cwd,
    args: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ "git", "ls-files", "-z" }, args });
    defer allocator.free(argv);
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = cwd,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.GitLsFilesFailed,
        else => return error.GitLsFilesFailed,
    }
    return result.stdout;
}

/// The paths that `listing` reports in the working directory. They live in `arena`.
pub fn list(io: std.Io, arena: std.mem.Allocator, args: []const []const u8, stdout_limit: usize) ![]const []const u8 {
    const stdout = try listing(io, arena, .inherit, args, stdout_limit);
    var paths: std.ArrayList([]const u8) = .empty;
    var pieces = std.mem.splitScalar(u8, stdout, 0);
    while (pieces.next()) |path| {
        if (path.len > 0) try paths.append(arena, path);
    }
    return paths.items;
}

/// The body of one file in the working tree. It lives in `arena`.
pub fn read(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_body_bytes));
}
