const std = @import("std");
const zts_cli = @import("zts_cli");
const zts = @import("zts");
const builtin = @import("builtin");
const CheckedPolicy = @import("serve_policy_types.zig").CheckedPolicy;
const execution_spec = @import("execution_spec.zig");
const handler_loader = @import("handler_loader.zig");

const precompile = zts_cli.precompile;
const check_context = zts_cli.check_context;

/// Run the check of `zttp check` on a source handler, with the project context
/// that `zttp check` reads, and print what it prints in text mode. A check that
/// counts any error prints the proof card and returns `error.SourceRefused`.
/// A handler that is not source needs no check. A project policy that the
/// check accepted comes back with the contract that the check built.
pub fn checkServeSource(
    allocator: std.mem.Allocator,
    handler: execution_spec.HandlerSource,
    project_start: ?[]const u8,
    sql_schema_path: ?[]const u8,
) !?CheckedPolicy {
    switch (handler) {
        .file_path, .inline_code, .prepared_eval => {},
        .embedded_bytecode, .appended_payload => return null,
    }
    var context = try check_context.CheckContext.load(allocator, project_start, sql_schema_path);
    defer context.deinit(allocator);

    // A file is read by the check, which prints a read failure. Source from `-e` is read here.
    const loaded = switch (handler) {
        .file_path => null,
        else => try handler_loader.load(allocator, handler),
    };
    defer if (loaded) |source| allocator.free(source.code);
    const target = if (loaded) |source| source.filename else handler.file_path;
    var options = context.options(false);
    options.prepared_eval = handler == .prepared_eval;
    options.repeat_strict_advisories_in_card = false;

    var result = (if (loaded) |source|
        precompile.runCheckOnlyFromSourceWithOptions(allocator, source.code, source.filename, options)
    else
        precompile.runCheckOnlyWithOptions(allocator, target, options)) catch |err| switch (err) {
        // The check printed the missing-schema line.
        error.MissingSqlSchema => return error.SourceRefused,
        error.FileNotFound => {
            if (!builtin.is_test) std.debug.print("Next: check the handler path, or run `serve` with no argument inside a project.\n", .{});
            return error.SourceRefused;
        },
        else => return err,
    };
    defer result.deinit(allocator);

    if (!builtin.is_test) check_context.printProofCard(allocator, &result, target);
    if (result.totalErrors() > 0) return error.SourceRefused;

    const policy_source = context.policy_source orelse return null;
    if (handler != .file_path) return null;
    var policy = try zts.handler_policy.parsePolicyJson(allocator, policy_source);
    errdefer policy.deinit(allocator);
    const contract = result.contract orelse return error.PolicyContextFailed;
    result.contract = null;
    return .{ .contract = contract, .policy = policy };
}
