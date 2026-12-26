//! The help spellings `--help`, `-h`, and bare `help`, for the commands that
//! accept all three.

const std = @import("std");

pub fn isHelpToken(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help");
}

/// Whether any argument is a help token.
pub fn hasHelpFlag(argv: []const []const u8) bool {
    for (argv) |arg| {
        if (isHelpToken(arg)) return true;
    }
    return false;
}
