const std = @import("std");
const zts_cli = @import("zts_cli");
const zts = @import("zts");
const builtin = @import("builtin");
const types = @import("serve_policy_types.zig");
const checked_source = @import("checked_source.zig");
const CheckedSource = checked_source.CheckedSource;
const handler_loader = @import("handler_loader.zig");
const cli_doctor = @import("cli_doctor.zig");

const precompile = zts_cli.precompile;
const check_context = zts_cli.check_context;

/// The longest entry file that the check reads.
const max_entry_bytes = 10 * 1024 * 1024;

/// Run the check of `zttp check` on a source handler, with the project context
/// that `zttp check` reads. A check that counts any error prints its report and
/// returns `error.SourceRefused`. A source file is read here, once, and comes
/// back in the result with the verdict, so the runtime runs the bytes that the
/// check saw. A handler that is not source needs no check.
pub fn checkServeSource(
    allocator: std.mem.Allocator,
    source: types.ServeSource,
    project_start: ?[]const u8,
    sql_schema_path: ?[]const u8,
    report: types.Report,
) !types.CheckedServe {
    return checkEntry(allocator, source, project_start, sql_schema_path, report) catch |err| {
        if (report == .pre_test and err != error.SourceRefused and !builtin.is_test) {
            std.debug.print("Pre-test check could not run: {}\n", .{err});
            std.debug.print("Next: run `zttp check` for full diagnostics.\n", .{});
            return error.SourceRefused;
        }
        return err;
    };
}

fn checkEntry(
    allocator: std.mem.Allocator,
    source: types.ServeSource,
    project_start: ?[]const u8,
    sql_schema_path: ?[]const u8,
    report: types.Report,
) !types.CheckedServe {
    switch (source) {
        .entry_file => {},
        .handler => |handler| switch (handler) {
            .inline_code, .prepared_eval => {},
            .embedded_bytecode, .appended_payload, .checked_file => return .{},
        },
    }
    var context = try check_context.CheckContext.load(allocator, project_start, sql_schema_path);
    defer context.deinit(allocator);

    var served: types.CheckedServe = .{};
    errdefer served.deinit(allocator);
    var timer = zts.compat.Timer.start() catch null;

    // Source from `-e` is copied here. A file is read here, once.
    var loaded: ?handler_loader.LoadedHandler = null;
    defer if (loaded) |inline_source| allocator.free(inline_source.code);
    switch (source) {
        .entry_file => |path| {
            const bytes = zts.file_io.readFile(allocator, path, max_entry_bytes) catch |err| {
                if (!builtin.is_test) std.debug.print("Error reading handler file '{s}': {s}\n", .{ path, precompile.readFailureReason(err) });
                if (err == error.FileNotFound) {
                    if (!builtin.is_test) std.debug.print("Next: check the handler path, or run `serve` with no argument inside a project.\n", .{});
                    return error.SourceRefused;
                }
                return err;
            };
            served.source = CheckedSource.adopt(allocator, path, bytes) catch |err| {
                allocator.free(bytes);
                return err;
            };
        },
        .handler => |handler| loaded = try handler_loader.load(allocator, handler),
    }
    const target = if (served.source) |entry| entry.path else loaded.?.filename;
    const bytes = if (served.source) |entry| entry.bytes else loaded.?.code;

    var options = context.options(false);
    options.prepared_eval = source == .handler and source.handler == .prepared_eval;
    options.repeat_strict_advisories_in_card = false;
    // The graph, the fault scan, and the refusal reread read each import through
    // this reader, so the set holds the bytes that the verdict came from.
    var capture: checked_source.CaptureReader = .{ .set = &served.imports, .set_allocator = allocator };
    options.import_reader = .{ .context = &capture, .read = checked_source.CaptureReader.read };

    var result = precompile.runCheckOnlyFromSourceWithOptions(allocator, bytes, target, options) catch |err| switch (err) {
        // The check printed the missing-schema line.
        error.MissingSqlSchema => return error.SourceRefused,
        else => return err,
    };
    defer result.deinit(allocator);

    if (result.totalErrors() > 0) {
        if (!builtin.is_test) switch (report) {
            .proof_card => check_context.printProofCard(allocator, &result, target),
            .pre_test => {
                std.debug.print("Pre-test check failed for {s}: {d} error(s)\n", .{ target, result.totalErrors() });
                cli_doctor.printCheckStageFailures(&result, "  ");
                cli_doctor.printCheckFailureSections(allocator, &result, target);
                std.debug.print("Next: fix the errors above, then rerun `zttp test`.\n", .{});
            },
        };
        return error.SourceRefused;
    }
    if (!builtin.is_test) check_context.printProofCard(allocator, &result, target);
    served.check_ms = if (timer) |*t| t.read() / std.time.ns_per_ms else 0;

    // Only a file has a contract for a watcher or a project policy to install.
    if (served.source == null) return served;
    if (context.policy_source) |policy_source| {
        served.policy = try zts.handler_policy.parsePolicyJson(allocator, policy_source);
        if (result.contract == null) return error.PolicyContextFailed;
    }
    served.contract = result.contract;
    result.contract = null;
    served.proof_trace_json = result.proof_trace_json;
    result.proof_trace_json = null;
    return served;
}
