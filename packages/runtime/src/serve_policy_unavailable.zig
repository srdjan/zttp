const std = @import("std");
const builtin = @import("builtin");
const types = @import("serve_policy_types.zig");

/// The minimal runtime has no analyzer, so it serves no source handler.
pub fn checkServeSource(
    _: std.mem.Allocator,
    source: types.ServeSource,
    _: ?[]const u8,
    _: ?[]const u8,
    _: types.Report,
) !types.CheckedServe {
    switch (source) {
        .entry_file => {},
        .handler => |handler| switch (handler) {
            .checked_file, .inline_code, .prepared_eval => {},
            .embedded_bytecode, .appended_payload => return .{},
        },
    }
    if (!builtin.is_test) {
        std.debug.print(
            "zttp-runtime serves a self-contained build only; run a source handler with `zttp serve`, or build a self-contained binary with `zttp build`\n",
            .{},
        );
    }
    return error.SourceRefused;
}
