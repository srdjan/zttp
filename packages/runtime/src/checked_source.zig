//! The source entry that one command checked, kept as the bytes it checked.
//!
//! The serve check reads the entry file once and returns it here. The server,
//! the test runner, and replay run these bytes and never read the path again,
//! so the verdict and the executed code come from one read. The local imports
//! of the entry follow the same rule through `ImportSet`.

const std = @import("std");
const zts = @import("zts");

/// The longest local import that the check reads.
const max_import_bytes = 10 * 1024 * 1024;

pub const CheckedSource = struct {
    /// The entry path as the check saw it. Runtimes use this string, because
    /// import keys derive from its directory. Owned.
    path: []const u8,
    /// The entry bytes that the check analyzed. Owned.
    bytes: []const u8,

    /// Take ownership of `bytes` (allocated with `allocator`) and copy `path`.
    pub fn adopt(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !CheckedSource {
        return .{ .path = try allocator.dupe(u8, path), .bytes = bytes };
    }

    pub fn deinit(self: *CheckedSource, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// The bytes of each local import that one check read, keyed by one absolute
/// normalized path. The module graph and the fault scan name one file with two
/// path forms (a joined relative path and a resolved absolute path), so every
/// insert and lookup resolves against the working directory at capture time.
pub const ImportSet = struct {
    cwd: ?[:0]const u8 = null,
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *ImportSet, allocator: std.mem.Allocator) void {
        if (self.cwd) |cwd| allocator.free(cwd);
        var it = self.files.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.files.deinit(allocator);
        self.* = .{};
    }

    pub fn count(self: *const ImportSet) usize {
        return self.files.count();
    }

    /// Store a copy of `bytes` for `path`. The first copy of a file stays.
    pub fn put(self: *ImportSet, allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
        const cwd = self.cwd orelse blk: {
            var io: std.Io.Threaded = .init_single_threaded;
            const dir = try std.process.currentPathAlloc(io.io(), allocator);
            self.cwd = dir;
            break :blk dir;
        };
        const key = try std.fs.path.resolve(allocator, &.{ cwd, path });
        errdefer allocator.free(key);
        const slot = try self.files.getOrPut(allocator, key);
        if (slot.found_existing) {
            allocator.free(key);
            return;
        }
        errdefer _ = self.files.remove(key);
        slot.value_ptr.* = try allocator.dupe(u8, bytes);
    }

    /// The stored bytes of `path`, borrowed from the set.
    pub fn get(self: *const ImportSet, allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
        const cwd = self.cwd orelse return null;
        const key = try std.fs.path.resolve(allocator, &.{ cwd, path });
        defer allocator.free(key);
        return self.files.get(key);
    }
};

/// An `ImportReader` for the serve check and the watch reload. The first read
/// of a file reads the inner reader (the disk when null) and stores the bytes in
/// `set`. Each later read of that file in the same check returns the stored
/// bytes, so the module graph, the fault scan, and the refusal reread agree
/// with each other and with the runtime that builds from `set`.
pub const CaptureReader = struct {
    pub const Inner = struct {
        context: *anyopaque,
        read: *const fn (context: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8,
    };

    set: *ImportSet,
    /// Owns the storage of `set`.
    set_allocator: std.mem.Allocator,
    inner: ?Inner = null,

    pub fn read(context: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *CaptureReader = @ptrCast(@alignCast(context));
        if (try self.set.get(self.set_allocator, path)) |stored| return allocator.dupe(u8, stored);
        const bytes = if (self.inner) |inner|
            try inner.read(inner.context, allocator, path)
        else
            try zts.file_io.readFile(allocator, path, max_import_bytes);
        errdefer allocator.free(bytes);
        try self.set.put(self.set_allocator, path, bytes);
        return bytes;
    }
};

test "an import set finds a file by a relative and by an absolute path" {
    const allocator = std.testing.allocator;
    var set: ImportSet = .{};
    defer set.deinit(allocator);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const absolute = try std.fs.path.join(allocator, &.{ cwd, "src/lib.ts" });
    defer allocator.free(absolute);

    try set.put(allocator, "src/./lib.ts", "export const a = 1;");

    try std.testing.expectEqualStrings("export const a = 1;", try set.get(allocator, "src/lib.ts") orelse return error.MissingRelativeImport);
    try std.testing.expectEqualStrings("export const a = 1;", try set.get(allocator, absolute) orelse return error.MissingAbsoluteImport);
    try std.testing.expect((try set.get(allocator, "src/other.ts")) == null);
}

test "an import set keeps the first bytes of a file" {
    const allocator = std.testing.allocator;
    var set: ImportSet = .{};
    defer set.deinit(allocator);

    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const absolute = try std.fs.path.join(allocator, &.{ cwd, "lib.ts" });
    defer allocator.free(absolute);
    try set.put(allocator, absolute, "old");
    try std.testing.expectEqualStrings("old", try set.get(allocator, "lib.ts") orelse return error.MissingRelativeImport);
    try set.put(allocator, "./lib.ts", "new");

    try std.testing.expectEqual(@as(usize, 1), set.count());
    try std.testing.expectEqualStrings("old", try set.get(allocator, "lib.ts") orelse return error.MissingRelativeImport);
}
