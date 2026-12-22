//! Response header names that a handler may not set: the server and runtime own them.
//! The HTTP token and header-pair checks live here too, so the checker, the engine, and
//! the runtime share one definition.

const std = @import("std");

/// RFC 7230 tchar: the characters a header field-name may contain. Anything
/// else - a space before the colon most of all - makes the line malformed.
fn isTokenChar(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

/// True when every byte of `name` is a tchar and there is at least one.
pub fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!isTokenChar(c)) return false;
    }
    return true;
}

/// True when `value` holds no CR, LF, or NUL, the bytes that split or end a header line.
pub fn isValidValue(value: []const u8) bool {
    return std.mem.findAny(u8, value, "\r\n\x00") == null;
}

/// True when `name` is an HTTP token and `value` is a valid header value.
pub fn isValidPair(name: []const u8, value: []const u8) bool {
    return isToken(name) and isValidValue(value);
}

/// Decides whether a response header name belongs to the server or the response helper
/// (framing, proof, and hop-by-hop headers). The server drops a handler header with such a name.
pub fn isReserved(name: []const u8) bool {
    const exact = [_][]const u8{
        "content-type",
        "content-length",
        "connection",
        "transfer-encoding",
        "keep-alive",
        "upgrade",
        "te",
        "trailer",
    };
    for (exact) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    const prefixes = [_][]const u8{ "proxy-", "zttp-", "x-zttp-" };
    for (prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

test "isReserved names the framing, hop-by-hop, and zttp headers" {
    try std.testing.expect(isReserved("content-type"));
    try std.testing.expect(isReserved("Content-Type"));
    try std.testing.expect(isReserved("CONTENT-LENGTH"));
    try std.testing.expect(isReserved("Connection"));
    try std.testing.expect(isReserved("transfer-ENCODING"));
    try std.testing.expect(isReserved("Keep-Alive"));
    try std.testing.expect(isReserved("Upgrade"));
    try std.testing.expect(isReserved("TE"));
    try std.testing.expect(isReserved("Trailer"));
    try std.testing.expect(isReserved("Proxy-Authenticate"));
    try std.testing.expect(isReserved("proxy-authorization"));
    try std.testing.expect(isReserved("Zttp-Attest"));
    try std.testing.expect(isReserved("zttp-proofs"));
    try std.testing.expect(isReserved("X-Zttp-Proof-Cache"));
    try std.testing.expect(isReserved("x-zttp-other"));
}

test "isReserved admits near misses and ordinary headers" {
    try std.testing.expect(!isReserved("x-zttpx"));
    try std.testing.expect(!isReserved("zttp"));
    try std.testing.expect(!isReserved("proxy"));
    try std.testing.expect(!isReserved("content-types"));
    try std.testing.expect(!isReserved("x-test"));
    try std.testing.expect(!isReserved("t"));
    try std.testing.expect(!isReserved("tee"));
    try std.testing.expect(!isReserved("x-zttp"));
    try std.testing.expect(!isReserved(""));
}

test "isToken accepts the tchar set and refuses a space, a colon, and an empty name" {
    try std.testing.expect(isToken("X-Custom_Header.1"));
    try std.testing.expect(isToken("!#$%&'*+-.^_`|~"));
    try std.testing.expect(!isToken(""));
    try std.testing.expect(!isToken("X Custom"));
    try std.testing.expect(!isToken("Bad:Name"));
}

test "isValidPair refuses CR, LF, and NUL in a value" {
    try std.testing.expect(isValidPair("X-Ok", "value-123"));
    try std.testing.expect(!isValidPair("X-Ok", "bad\r\nvalue"));
    try std.testing.expect(!isValidPair("X-Ok", "bad\x00value"));
    try std.testing.expect(!isValidPair("Bad Name", "ok"));
}
