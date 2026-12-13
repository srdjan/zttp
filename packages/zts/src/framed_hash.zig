//! The length-framed SHA-256 encoding that stored and pinned identities use.
//!
//! Framing keeps field boundaries unambiguous: "ab" then "c" never hashes like
//! "a" then "bc". The bytes below are part of every identity built on them, so
//! changing one byte here moves the corpus, evidence, catalog, and kernel hashes.

const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Feeds `hasher` the byte length as 8 big-endian bytes, then `bytes`.
pub fn frame(hasher: *Sha256, bytes: []const u8) void {
    frameWithEndian(hasher, bytes, .big);
}

/// Feeds the length in the byte order specified by an existing encoding.
pub fn frameWithEndian(hasher: *Sha256, bytes: []const u8, comptime endian: std.builtin.Endian) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), endian);
    hasher.update(&length);
    hasher.update(bytes);
}

/// Frames `label`, then frames `value`.
pub fn field(hasher: *Sha256, label: []const u8, value: []const u8) void {
    frame(hasher, label);
    frame(hasher, value);
}

/// Frames `label`, then frames `value` as 8 big-endian bytes.
pub fn u64Field(hasher: *Sha256, label: []const u8, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    field(hasher, label, &bytes);
}
