//! Full-write POSIX descriptor helper for Pi terminal and stderr output.

const std = @import("std");
const zts = @import("zts");

/// Write all bytes to `fd`, retrying on EINTR and continuing across short
/// writes. Fatal write errors stop output instead of panicking terminal UI paths.
pub fn writeAll(fd: std.c.fd_t, bytes: []const u8) void {
    zts.file_io.writeAllFd(fd, bytes) catch {};
}
