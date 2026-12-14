const std = @import("std");
const builtin = @import("builtin");
const CheckedPolicy = @import("serve_policy_types.zig").CheckedPolicy;
const execution_spec = @import("execution_spec.zig");

/// The minimal runtime has no analyzer, so it serves no source handler.
pub fn checkServeSource(
    _: std.mem.Allocator,
    handler: execution_spec.HandlerSource,
    _: ?[]const u8,
    _: ?[]const u8,
) !?CheckedPolicy {
    switch (handler) {
        .file_path, .inline_code, .prepared_eval => {},
        .embedded_bytecode, .appended_payload => return null,
    }
    if (!builtin.is_test) {
        std.debug.print(
            "zttp-runtime serves a self-contained build only; run a source handler with `zttp serve`, or build a self-contained binary with `zttp build`\n",
            .{},
        );
    }
    return error.SourceRefused;
}
