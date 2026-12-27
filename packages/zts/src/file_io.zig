const std = @import("std");
const builtin = @import("builtin");

var temp_file_counter: std.atomic.Value(u64) = .init(0);

/// Read a file synchronously using POSIX operations (for use before Io is initialized).
/// Reads in 4KB chunks without fstat to avoid libc/Linux compatibility issues.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, max_size: usize) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const fd = try std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0);
    defer std.Io.Threaded.closeFd(fd);

    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    var chunk: [4096]u8 = undefined;
    while (true) {
        const bytes_read = try std.posix.read(fd, &chunk);
        if (bytes_read == 0) break;
        if (buffer.items.len + bytes_read > max_size) return error.FileTooBig;
        try buffer.appendSlice(allocator, chunk[0..bytes_read]);
    }

    return buffer.toOwnedSlice(allocator);
}

/// Read up to `window` bytes from the END of a file. When the window does not
/// begin at offset 0 the (likely partial) leading line is dropped, so the
/// result starts at the first complete line. Used as a graceful fallback for
/// append-only logs that have grown past a read cap. Returns an owned,
/// exactly-sized slice the caller frees.
pub fn readFileTail(allocator: std.mem.Allocator, path: []const u8, window: usize) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const fd = try std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0);
    defer std.Io.Threaded.closeFd(fd);

    const st = try fstatFd(fd);
    const start: u64 = if (st.size > window) st.size - window else 0;

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    var offset: u64 = start;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const result = std.c.pread(fd, &chunk, chunk.len, @intCast(offset));
        if (result < 0) {
            if (std.posix.errno(result) == .INTR) continue;
            return error.ReadFailed;
        }
        const n: usize = @intCast(result);
        if (n == 0) break;
        try buffer.appendSlice(allocator, chunk[0..n]);
        offset += n;
    }

    var data: []const u8 = buffer.items;
    if (start > 0) {
        if (std.mem.findScalar(u8, data, '\n')) |nl| {
            data = data[nl + 1 ..];
        } else {
            data = data[0..0];
        }
    }
    return try allocator.dupe(u8, data);
}

/// Check whether a file exists using POSIX open (no fstat/libc dependency).
pub fn fileExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(path_z);
    const fd = std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0) catch return false;
    std.Io.Threaded.closeFd(fd);
    return true;
}

/// Write every byte of `bytes` to `fd`. Retry after EINTR and continue after a
/// short write. Fail with `error.WriteFailed` on a negative result or a zero result.
pub fn writeAllFd(fd: std.c.fd_t, bytes: []const u8) error{WriteFailed}!void {
    var total: usize = 0;
    while (total < bytes.len) {
        const result = std.c.write(fd, bytes[total..].ptr, bytes.len - total);
        if (result < 0) {
            if (std.posix.errno(result) == .INTR) continue;
            return error.WriteFailed;
        }
        if (result == 0) return error.WriteFailed;
        total += @intCast(result);
    }
}

/// Write a file synchronously and atomically using POSIX operations. New files
/// are created 0600: callers include session transcripts, project memory, and
/// edited handler source, which carry tool output that must not be
/// world-readable. Overwriting an existing regular file preserves its mode bits
/// (`0o777`); symlink destinations are refused with `error.SymlinkRefused`.
///
/// The write goes to a sibling temp file in the same directory, is fsynced,
/// then renamed over the destination. A crash or a partial write therefore
/// leaves either the old file or the complete new file, never a truncated one -
/// critical for the expert apply_edit path, which would otherwise leave the
/// user's working handler corrupt and unrecoverable.
pub fn writeFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    // Inspect destination without following a leaf symlink: symlinks are
    // refused, and existing regular files keep their mode bits on the temp fd
    // before fsync/rename.
    const preserved_mode: ?u32 = if (try lstatModeNoFollow(path_z)) |mode| blk: {
        if (std.c.S.ISLNK(mode)) return error.SymlinkRefused;
        if (std.c.S.ISREG(mode)) break :blk mode & 0o777;
        break :blk null;
    } else null;

    // Build a sibling temp path in the same directory so rename(2) is atomic
    // (same filesystem). PID + atomic counter keeps concurrent writers from colliding.
    const dir = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);
    const seq = temp_file_counter.fetchAdd(1, .monotonic);
    const tmp_path = try allocator.print("{s}/.{s}.tmp.{d}.{d}", .{ dir, base, std.c.getpid(), seq });
    defer allocator.free(tmp_path);

    const tmp_path_z = try allocator.dupeSentinel(u8, tmp_path, 0);
    defer allocator.free(tmp_path_z);

    // O_EXCL: never follow or clobber an existing path at the temp location.
    const fd = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        tmp_path_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
        0o600,
    );
    // On any failure after creating the temp file, remove the stray sibling so
    // a partial write never lingers. The fd itself is closed below, before the
    // rename, so this only unlinks.
    errdefer _ = std.c.unlink(tmp_path_z);

    {
        defer std.Io.Threaded.closeFd(fd);
        writeAllFd(fd, data) catch return error.WriteFailure;
        if (preserved_mode) |mode| {
            while (true) {
                const chmod_rc = std.c.fchmod(fd, @intCast(mode));
                if (chmod_rc == 0) break;
                if (std.c.errno(chmod_rc) == .INTR) continue;
                return error.WriteFailure;
            }
        }
        // Flush to disk before the rename so the renamed file has full content.
        while (true) {
            const sync_rc = std.c.fsync(fd);
            if (sync_rc == 0) break;
            if (std.posix.errno(sync_rc) == .INTR) continue;
            return error.WriteFailure;
        }
    }

    if (try lstatModeNoFollow(path_z)) |mode| {
        if (std.c.S.ISLNK(mode)) return error.SymlinkRefused;
    }
    if (std.c.rename(tmp_path_z, path_z) != 0) return error.WriteFailure;
}

fn lstatModeNoFollow(path_z: [:0]const u8) error{StatFailed}!?u32 {
    if (builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(linux.AT.FDCWD, path_z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &stx);
        switch (linux.errno(rc)) {
            .SUCCESS => return stx.mode,
            .NOENT => return null,
            else => return error.StatFailed,
        }
    }
    var st: std.c.Stat = undefined;
    const rc = std.c.fstatat(std.c.AT.FDCWD, path_z, &st, std.c.AT.SYMLINK_NOFOLLOW);
    if (rc != 0) {
        if (std.c.errno(rc) == .NOENT) return null;
        return error.StatFailed;
    }
    return @intCast(st.mode);
}

const ExclusiveCommitCapability = struct {
    context: ?*anyopaque = null,
    before_link: *const fn (?*anyopaque, []const u8) anyerror!void = noOpBeforeExclusiveLink,

    fn beforeLink(self: ExclusiveCommitCapability, path: []const u8) !void {
        try self.before_link(self.context, path);
    }
};

fn noOpBeforeExclusiveLink(_: ?*anyopaque, _: []const u8) !void {}

/// Create a new file without replacing an existing destination. The complete
/// contents are fsynced to a sibling temp, then linked to the destination. The
/// hard link is atomic and fails if another writer created the destination.
pub fn writeFileCreateExclusive(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    return writeFileCreateExclusiveWithCommit(allocator, path, data, .{});
}

fn writeFileCreateExclusiveWithCommit(
    allocator: std.mem.Allocator,
    path: []const u8,
    data: []const u8,
    commit: ExclusiveCommitCapability,
) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = std.Io.File.Permissions.fromMode(0o600),
        .replace = false,
    });
    defer atomic_file.deinit(io);

    try atomic_file.file.writeStreamingAll(io, data);
    try atomic_file.file.sync(io);

    try commit.beforeLink(path);
    try atomic_file.link(io);
}

pub const FdStat = struct { size: u64, mode: u32 };

/// Size and permission bits of an open fd. `std.c.fstat` is deliberately
/// unexported on Linux (glibc versions its stat symbols), so the Linux arm
/// goes through the statx syscall - the stable kernel interface std.Io's own
/// backend uses - and other POSIX systems use libc fstat.
pub fn fstatFd(fd: std.c.fd_t) error{StatFailed}!FdStat {
    if (builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true }, &stx);
        if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
        return .{ .size = stx.size, .mode = stx.mode };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return error.StatFailed;
    return .{ .size = @intCast(st.size), .mode = st.mode };
}

/// Open a file for append writes, creating it (0600, see writeFile) if
/// missing. Returns the raw POSIX fd; caller is responsible for closing with
/// `std.Io.Threaded.closeFd`.
pub fn openAppend(allocator: std.mem.Allocator, path: []const u8) !std.c.fd_t {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    return std.posix.openatZ(
        std.posix.AT.FDCWD,
        path_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
        0o600,
    ) catch return error.FileOpenFailed;
}

/// Read a file for ModuleGraph.build(). The error set is a subset of the graph's
/// `ReadFileError`, so the function coerces to `ReadFileFn`.
pub fn readFileForModuleGraph(allocator: std.mem.Allocator, path: []const u8) error{ FileNotFound, FileTooBig, OutOfMemory }![]const u8 {
    return readFile(allocator, path, 10 * 1024 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileTooBig => return error.FileTooBig,
        else => return error.FileNotFound,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

// std.testing.tmpDir creates `.zig-cache/tmp/<sub_path>` under cwd but exposes
// only an `Io.Dir` and the sub_path string. Reconstruct the absolute path from
// cwd so the absolute-path file ops in this module can reach the tmpdir.
fn tmpFilePath(allocator: std.mem.Allocator, tmp: std.testing.TmpDir, name: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.c.getcwd(&cwd_buf, cwd_buf.len) == null) return error.CwdUnavailable;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    return std.fs.path.join(allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn statMode(allocator: std.mem.Allocator, path: []const u8) !u32 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const fd = try std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0);
    defer std.Io.Threaded.closeFd(fd);
    return (try fstatFd(fd)).mode;
}

test "writeFile creates new files with mode 0600" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tmpFilePath(allocator, tmp, "transcript.jsonl");
    defer allocator.free(path);
    try writeFile(allocator, path, "line\n");

    const mode = try statMode(allocator, path);
    try testing.expectEqual(@as(u32, 0o600), mode & 0o777);
}

test "writeFile preserves mode 0644 and 0755 on existing regular files" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path_644 = try tmpFilePath(allocator, tmp, "config.json");
    defer allocator.free(path_644);
    try writeFile(allocator, path_644, "original\n");
    const path_644_z = try allocator.dupeSentinel(u8, path_644, 0);
    defer allocator.free(path_644_z);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(path_644_z, 0o644));
    try testing.expectEqual(@as(u32, 0o644), (try statMode(allocator, path_644)) & 0o777);

    try writeFile(allocator, path_644, "updated\n");
    try testing.expectEqual(@as(u32, 0o644), (try statMode(allocator, path_644)) & 0o777);
    const updated_644 = try readFile(allocator, path_644, 1024);
    defer allocator.free(updated_644);
    try testing.expectEqualStrings("updated\n", updated_644);

    const path_755 = try tmpFilePath(allocator, tmp, "run.sh");
    defer allocator.free(path_755);
    try writeFile(allocator, path_755, "echo 1\n");
    const path_755_z = try allocator.dupeSentinel(u8, path_755, 0);
    defer allocator.free(path_755_z);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(path_755_z, 0o755));
    try testing.expectEqual(@as(u32, 0o755), (try statMode(allocator, path_755)) & 0o777);

    try writeFile(allocator, path_755, "echo 2\n");
    try testing.expectEqual(@as(u32, 0o755), (try statMode(allocator, path_755)) & 0o777);
    const updated_755 = try readFile(allocator, path_755, 1024);
    defer allocator.free(updated_755);
    try testing.expectEqualStrings("echo 2\n", updated_755);
}

test "writeFile refuses symlink without modifying symlink or target" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const target_path = try tmpFilePath(allocator, tmp, "target.txt");
    defer allocator.free(target_path);
    try writeFile(allocator, target_path, "keep-me\n");

    const link_path = try tmpFilePath(allocator, tmp, "link.txt");
    defer allocator.free(link_path);
    const target_z = try allocator.dupeSentinel(u8, target_path, 0);
    defer allocator.free(target_z);
    const link_z = try allocator.dupeSentinel(u8, link_path, 0);
    defer allocator.free(link_z);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(target_z, link_z));

    try testing.expectError(error.SymlinkRefused, writeFile(allocator, link_path, "overwritten\n"));

    var readlink_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.c.readlink(link_z, &readlink_buf, readlink_buf.len);
    try testing.expectEqual(@as(isize, @intCast(target_path.len)), n);
    try testing.expectEqualStrings(target_path, readlink_buf[0..target_path.len]);

    const target_contents = try readFile(allocator, target_path, 1024);
    defer allocator.free(target_contents);
    try testing.expectEqualStrings("keep-me\n", target_contents);

    const missing_target = try tmpFilePath(allocator, tmp, "missing.txt");
    defer allocator.free(missing_target);
    const missing_target_z = try allocator.dupeSentinel(u8, missing_target, 0);
    defer allocator.free(missing_target_z);
    const dangling_link = try tmpFilePath(allocator, tmp, "dangling.txt");
    defer allocator.free(dangling_link);
    const dangling_link_z = try allocator.dupeSentinel(u8, dangling_link, 0);
    defer allocator.free(dangling_link_z);
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target_z, dangling_link_z));

    try testing.expectError(error.SymlinkRefused, writeFile(allocator, dangling_link, "new\n"));
    const dn = std.c.readlink(dangling_link_z, &readlink_buf, readlink_buf.len);
    try testing.expectEqual(@as(isize, @intCast(missing_target.len)), dn);
    try testing.expectEqualStrings(missing_target, readlink_buf[0..missing_target.len]);
    try testing.expect(!fileExists(allocator, missing_target));
}

test "writeFileCreateExclusive preserves an existing file" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tmpFilePath(allocator, tmp, "README.md");
    defer allocator.free(path);
    try writeFileCreateExclusive(allocator, path, "original\n");
    try testing.expectError(error.PathAlreadyExists, writeFileCreateExclusive(allocator, path, "replacement\n"));

    const contents = try readFile(allocator, path, 1024);
    defer allocator.free(contents);
    try testing.expectEqualStrings("original\n", contents);
}

const ExclusiveRaceTarget = struct {
    allocator: std.mem.Allocator,
    contents: []const u8,

    fn create(context: ?*anyopaque, path: []const u8) !void {
        const self: *ExclusiveRaceTarget = @ptrCast(@alignCast(context.?));
        try writeFileCreateExclusive(self.allocator, path, self.contents);
    }
};

test "writeFileCreateExclusive does not clobber a target that appears before commit" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tmpFilePath(allocator, tmp, "race.txt");
    defer allocator.free(path);
    var race = ExclusiveRaceTarget{ .allocator = allocator, .contents = "winner\n" };

    try testing.expectError(error.PathAlreadyExists, writeFileCreateExclusiveWithCommit(
        allocator,
        path,
        "loser\n",
        .{ .context = &race, .before_link = ExclusiveRaceTarget.create },
    ));

    const contents = try readFile(allocator, path, 1024);
    defer allocator.free(contents);
    try testing.expectEqualStrings("winner\n", contents);
}

test "openAppend creates new files with mode 0600" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try tmpFilePath(allocator, tmp, "memory.md");
    defer allocator.free(path);
    const fd = try openAppend(allocator, path);
    std.Io.Threaded.closeFd(fd);

    const mode = try statMode(allocator, path);
    try testing.expectEqual(@as(u32, 0o600), mode & 0o777);
}

test "writeAllFd writes every byte to a pipe and fails for fd -1" {
    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer std.Io.Threaded.closeFd(fds[0]);
    defer std.Io.Threaded.closeFd(fds[1]);

    try writeAllFd(fds[1], "hello pipe");
    var buf: [10]u8 = undefined;
    const n = std.c.read(fds[0], &buf, buf.len);
    try testing.expectEqual(@as(isize, 10), n);
    try testing.expectEqualStrings("hello pipe", &buf);

    try testing.expectError(error.WriteFailed, writeAllFd(-1, "x"));
}
