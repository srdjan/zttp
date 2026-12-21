//! The source entry that one command checked, kept as the bytes it checked.
//!
//! The serve check reads the entry file once and returns it here. The server,
//! the test runner, and replay run these bytes and never read the path again,
//! so the verdict and the executed code come from one read.

const std = @import("std");

/// One local import that the check read. Empty until the check captures its
/// imports (the next unit fills `CheckedSource.imports`).
pub const ImportFile = struct {
    path: []const u8,
    bytes: []const u8,
};

pub const CheckedSource = struct {
    /// The entry path as the check saw it. Runtimes use this string, because
    /// import keys derive from its directory. Owned.
    path: []const u8,
    /// The entry bytes that the check analyzed. Owned.
    bytes: []const u8,
    /// The local imports that the check read. Empty for now.
    imports: []const ImportFile = &.{},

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
