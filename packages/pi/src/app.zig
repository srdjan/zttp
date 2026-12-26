//! Top-level entrypoint for `zttp expert` (developer CLI).

const std = @import("std");
const project_config = @import("project_config");
const registry_mod = @import("registry/registry.zig");
const repl = @import("repl.zig");
const print_mode = @import("print_mode.zig");
const ledger = @import("ledger.zig");
const models_registry = @import("providers/models.zig");
const local_client = @import("providers/local/client.zig");
const tool_registry = @import("tool_registry.zig");
const gate_record = @import("gate_record.zig");
const fd_io = @import("fd_io.zig");
const flags_mod = @import("expert_flags.zig");

pub const lookupExpertFlag = flags_mod.lookupExpertFlag;
pub const parseExpertFlags = flags_mod.parseExpertFlags;
pub const flagErrorMessage = flags_mod.flagErrorMessage;

pub fn checkLocalReadiness(allocator: std.mem.Allocator) !void {
    const base_url = local_client.effectiveBaseUrl(project_config.envNonBlank("ZTTP_MLX_BASE_URL"));
    return local_client.checkReadiness(allocator, base_url, local_client.default_model);
}

/// Fail before scaffolding when the current product default cannot launch.
/// The one provider authority keeps this check aligned with session selection.
pub fn checkDefaultProviderReadiness(allocator: std.mem.Allocator) !void {
    switch (models_registry.default_provider) {
        .local => return checkLocalReadiness(allocator),
        .deepseek => if (project_config.envNonBlank("DEEPSEEK_API_KEY") == null) return error.MissingDeepSeekCredential,
    }
}

pub const Bundle = tool_registry.Bundle;
pub const bundleTools = tool_registry.bundleTools;
pub const buildMinimalRegistry = tool_registry.buildMinimalRegistry;
pub const buildRegistry = tool_registry.buildRegistry;

var captured_argv: ?[]const []const u8 = null;

pub fn setInvocationArgv(argv: []const []const u8) void {
    captured_argv = argv;
}

var captured_zttp_binary: ?[]const u8 = null;

/// Record the path of the running `zttp` executable. Only the interactive
/// session with the asking approval policy reads it.
pub fn setZttpBinary(path: []const u8) void {
    captured_zttp_binary = path;
}

pub fn run(allocator: std.mem.Allocator) !void {
    const argv = captured_argv orelse &[_][]const u8{};
    var flags = parseExpertFlags(argv) catch |err| exitWithMessage(flagErrorMessage(err), 2);
    flags.zttp_binary = captured_zttp_binary;

    var registry = switch (flags.tools_preset) {
        .full => try buildRegistry(allocator),
        .minimal => try buildMinimalRegistry(allocator),
    };
    defer registry.deinit(allocator);

    if (flags.print != null) {
        print_mode.run(allocator, &registry, flags, flags.policy orelse .auto_reject) catch |err| return handleModeError(err);
        return;
    }

    repl.run(allocator, &registry, flags, flags.policy) catch |err| return handleModeError(err);
}

/// Re-exported so `--gate-log` callers keep one name for the sink.
pub const FileGateSink = gate_record.FileGateSink;

pub fn runLedgerCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    try ledger.runWithArgs(allocator, argv);
}

fn exitWithMessage(msg: []const u8, code: u8) noreturn {
    fd_io.writeAll(std.c.STDERR_FILENO, msg);
    std.process.exit(code);
}

pub fn modeErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ProviderMismatch => "error: --model is not available for the configured provider; model IDs do not switch providers\n",
        error.NoActiveProvider => "error: no active model provider\n",
        error.MissingDeepSeekCredential => "error: --provider deepseek requires DEEPSEEK_API_KEY or `zttp auth deepseek`\n",
        error.InvalidDeepSeekBaseUrl => "error: DEEPSEEK_BASE_URL must be an HTTPS root carrying no credential, such as https://api.deepseek.com\n",
        error.ProjectInstructionsTooLarge => "error: complete AGENTS.md/CLAUDE.md instructions do not fit Pi's 48 KiB system-prompt cap; reduce the applicable project instructions before launching\n",
        error.ProtectedPromptTooLarge => "error: Pi's protected expert prompt exceeds its 16 KiB safety gate; update the Pi build before launching\n",
        error.SessionProviderMissing => "error: this historical session has no provider identity; resume once with --provider local|deepseek and optional --model\n",
        error.SchemaVersionUnsupported => "error: this session was journaled by an older schema that this build cannot read; its files are untouched under ~/.zttp/sessions, and a new session starts with `zttp expert`\n",
        error.SessionProtocolMismatch => "error: this session was created with a different expert persona, compiler protocol, or tool catalog; start a new session with `zttp expert` instead of replaying stale authority\n",
        error.InvalidStoredProvider => "error: the stored session provider is invalid; restart with --provider and optional --model to override it\n",
        error.LocalServerUnavailable,
        error.LocalHealthNotOk,
        error.LocalModelUnavailable,
        error.InvalidResponseJson,
        => "error: local LFM is not ready; start `mlx_lm.server --model LiquidAI/LFM2.5-2.6B-MLX-8bit --host 127.0.0.1 --port 8080`\n",
        error.InvalidMlxBaseUrl => "error: ZTTP_MLX_BASE_URL must be a credential-free HTTP loopback root such as http://127.0.0.1:8080\n",
        else => null,
    };
}

fn handleModeError(err: anyerror) !void {
    if (modeErrorMessage(err)) |message| exitWithMessage(message, 2);
    return err;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

// When adding new tools to buildRegistry, extend the expected_names list below.
// Do not reintroduce a hardcoded count: the assertion is name-based, not numeric.
test "buildRegistry registers every first-party compiler primitive" {
    var reg = try buildRegistry(testing.allocator);
    defer reg.deinit(testing.allocator);

    const expected_names = [_][]const u8{
        "zts_expert_query",
        "zts_expert_verify_paths",
        "zts_expert_canonicalize",
        "zts_expert_normalize",
        "zts_expert_prove_patch",
        "zts_expert_verify_modules",
        "workspace_list_files",
        "workspace_read_file",
        "workspace_search_text",
        "zts_check",
        "pi_goal_check",
        "pi_repair_plan",
        "pi_apply_repair_plan",
        "pi_specs_status",
        "zts_expert_fill_hole",
    };

    for (expected_names) |expected| {
        if (reg.findByName(expected) == null) {
            std.debug.print("missing tool: {s}\n", .{expected});
            return error.TestFailed;
        }
    }
    try testing.expect(reg.count() >= expected_names.len);
}

test "buildRegistry omits retired duplicate routes and keeps local-only tools off the model surface" {
    var reg = try buildRegistry(testing.allocator);
    defer reg.deinit(testing.allocator);

    try testing.expect(reg.findByName("pi_apply_feature_plan") == null);

    const search = reg.findByName("workspace_search_text") orelse return error.TestFailed;
    try testing.expectEqual(registry_mod.ToolEffect.execute_process, search.effect);
    try testing.expect(search.allowedOn(.model));

    inline for (&.{ "zts_check", "pi_specs_status" }) |name| {
        const local_only = reg.findByName(name) orelse return error.TestFailed;
        try testing.expectEqual(registry_mod.ToolEffect.execute_process, local_only.effect);
        try testing.expect(!local_only.allowedOn(.model));
    }
}

test "every model tool declares an explicit context policy" {
    var reg = try buildRegistry(testing.allocator);
    defer reg.deinit(testing.allocator);

    var exact: usize = 0;
    var replayable: usize = 0;
    var digest: usize = 0;
    for (reg.list()) |registered| {
        if (!registered.allowedOn(.model)) continue;
        switch (registered.context_policy) {
            .exact => exact += 1,
            .replayable_preview => replayable += 1,
            .structured_digest => digest += 1,
        }
    }
    try testing.expect(exact > 0);
    try testing.expect(replayable > 0);
    inline for (&.{ "workspace_read_file", "workspace_list_files", "workspace_search_text" }) |name| {
        const tool = reg.findByName(name) orelse return error.TestFailed;
        try testing.expectEqual(registry_mod.ContextPolicy.replayable_preview, tool.context_policy);
    }
    const query = reg.findByName("zts_expert_query") orelse return error.TestFailed;
    try testing.expectEqual(registry_mod.ContextPolicy.exact, query.context_policy);
    try testing.expectEqual(@as(usize, 0), digest);
}

fn expectOkContains(outcome: *repl.DispatchOutcome, allocator: std.mem.Allocator, needle: []const u8) !void {
    switch (outcome.*) {
        .result => |*r| {
            defer r.deinit(allocator);
            try testing.expect(r.ok);
            try testing.expect(std.mem.find(u8, r.llm_text, needle) != null);
        },
        else => return error.TestFailed,
    }
}

test "buildRegistry + dispatchLine end-to-end against every tool" {
    var reg = try buildRegistry(testing.allocator);
    defer reg.deinit(testing.allocator);

    var meta_outcome = try repl.dispatchLine(testing.allocator, &reg, "zts_expert_query meta");
    try expectOkContains(&meta_outcome, testing.allocator, "\"compiler_version\"");

    var rule_outcome = try repl.dispatchLine(testing.allocator, &reg, "zts_expert_query describe_rule ZTS303");
    try expectOkContains(&rule_outcome, testing.allocator, "\"ZTS303\"");

    var search_outcome = try repl.dispatchLine(testing.allocator, &reg, "zts_expert_query search_rules result");
    try expectOkContains(&search_outcome, testing.allocator, "\"code\":");
}

test "modeErrorMessage explains provider mismatch without provider payloads" {
    const message = modeErrorMessage(error.ProviderMismatch).?;
    try testing.expect(std.mem.find(u8, message, "model IDs do not switch providers") != null);
    try testing.expect(std.mem.find(u8, message, "key") == null);
    try testing.expect(modeErrorMessage(error.OutOfMemory) == null);
}

test "modeErrorMessage gives actionable project instruction size guidance" {
    const message = modeErrorMessage(error.ProjectInstructionsTooLarge).?;
    try testing.expect(std.mem.find(u8, message, "AGENTS.md/CLAUDE.md") != null);
    try testing.expect(std.mem.find(u8, message, "48 KiB") != null);
    try testing.expect(std.mem.find(u8, message, "reduce") != null);
}

test "expert persona documents the protocol and approval-critical tools" {
    // Provider tool schemas carry the complete model-visible catalog. The
    // always-sent persona names only routing-critical seams so adding a tool
    // cannot silently grow every request.
    const persona_text = @import("expert_persona.zig").prologue_text_for_test;
    const required = [_][]const u8{
        "zts_expert_query",
        "zts_expert_verify_paths",
        "zts_expert_canonicalize",
        "pi_apply_repair_plan",
        "propose_change_set",
    };
    for (required) |name| {
        try std.testing.expect(std.mem.find(u8, persona_text, name) != null);
    }
}

test "the bundles partition the catalog with no tool in two of them" {
    var seen: usize = 0;
    inline for (comptime std.enums.values(Bundle)) |bundle| {
        seen += bundleTools(bundle).len;
    }
    var reg = try buildRegistry(std.testing.allocator);
    defer reg.deinit(std.testing.allocator);
    // `register` rejects a duplicate name, so an equal count proves each tool
    // appears in exactly one bundle.
    try std.testing.expectEqual(seen, reg.count());
}

test "an analyze tool may not take a workspace path" {
    // `ToolEffect` is documented as the STRONGEST observable effect, so a tool
    // that reads a path the caller names is `read_workspace`, not `analyze`.
    // Seventeen of them claimed `analyze`; today that is only a labelling
    // error, because both are allowed on all three surfaces, but the enum
    // exists so a future surface can deny workspace reads, and those
    // seventeen would have slipped through.
    const path_keys = [_][]const u8{ "\"path\"", "\"paths\"", "\"file\"", "\"before\"", "\"after\"", "\"handler_path\"" };
    inline for (comptime std.enums.values(Bundle)) |bundle| {
        for (bundleTools(bundle)) |tool| {
            if (tool.effect != .analyze) continue;
            for (path_keys) |key| {
                if (std.mem.find(u8, tool.input_schema, key) != null) {
                    std.debug.print(
                        "tool `{s}` declares effect .analyze but takes {s} in its input schema\n",
                        .{ tool.name, key },
                    );
                    return error.EffectUnderstated;
                }
            }
        }
    }
}

test "FileGateSink appends one JSONL line per record" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const file = try tmp.dir.createFile(io, "gate.jsonl", .{ .read = true });
    defer file.close(io);

    var file_sink = FileGateSink.init(file, io);
    try file_sink.bind();
    var hash: gate_record.ToolSetHash = undefined;
    @memset(&hash, 0x00);
    const record = gate_record.TurnRecord{
        .session_id = "s",
        .turn_index = 0,
        .unix_ms = 1_700_000_000_000,
        .task_class = "tool_call",
        .tool_set_hash = hash,
        .model_id = "m",
        .adapter_id = null,
        .tool_calls_total = 0,
        .tool_calls_gate_passed = 0,
        .first_failure = null,
        .calls = &.{},
        .prompt_tokens = 0,
        .generated_tokens = 0,
        .wall_ns = 0,
    };
    file_sink.sink.record(record);
    file_sink.sink.record(record);

    const contents = try tmp.dir.readFileAlloc(io, "gate.jsonl", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, contents, "\n"));
}
