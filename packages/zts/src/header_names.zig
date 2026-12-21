//! Response header names that a handler may not set: the server and runtime own them.

const std = @import("std");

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
