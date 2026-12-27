//! A synthetic one-reply local cassette for the simulator tests.

const std = @import("std");
const model_request = @import("../providers/model_request.zig");

/// Non-streaming Chat Completions. It carries no request digest: see `bind`.
pub const bytes =
    "{\"v\":1,\"provider\":\"local\",\"scenario\":\"chat_completion\",\"stream\":false," ++
    "\"recorded_at\":\"2026-05-28T00:00:00Z\",\"synthetic\":true}\n" ++
    "{\"body\":\"{\\\"choices\\\":[{\\\"finish_reason\\\":\\\"stop\\\"," ++
    "\\\"message\\\":{\\\"content\\\":\\\"hello world\\\"}}]," ++
    "\\\"usage\\\":{\\\"prompt_tokens\\\":12,\\\"completion_tokens\\\":3}}\"}\n";

/// `bytes` with the request digest that a local response requires in its header.
pub fn bind(
    allocator: std.mem.Allocator,
    request_sha256: model_request.Sha256Hex,
) ![]u8 {
    const newline = std.mem.findScalar(u8, bytes, '\n') orelse
        return error.MalformedTestCassette;
    if (newline == 0 or bytes[newline - 1] != '}') {
        return error.MalformedTestCassette;
    }
    return allocator.print("{s},\"request_sha256\":\"{s}\"{s}", .{
        bytes[0 .. newline - 1],
        request_sha256.slice(),
        bytes[newline - 1 ..],
    });
}
