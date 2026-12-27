//! The text form of a SHA-256 digest that Pi writes. This file imports only
//! `std`, so each module that checks a stored digest can import it.

const std = @import("std");

/// True for exactly 64 lower-case hex digits.
pub fn isLower(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}
