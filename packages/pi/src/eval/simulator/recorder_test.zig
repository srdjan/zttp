const std = @import("std");
const testing = std.testing;
const zts = @import("zts");

const artifact = @import("artifact.zig");
const observation = @import("observation.zig");
const promotion = @import("promotion.zig");
const recorder_mod = @import("recorder.zig");
const runner_mod = @import("runner.zig");
const capture_sink = @import("../../providers/capture_sink.zig");
const cassette_client = @import("../cassette_client.zig");
const cassette_record = @import("../cassette_record.zig");
const agent = @import("../../agent.zig");
const agent_admission = @import("../../agent_admission.zig");
const compaction = @import("../../compaction.zig");
const context_budget = @import("../../context_budget.zig");
const model_client = @import("model_client.zig");
const local_client = @import("../../providers/local/client.zig");
const model_request = @import("../../providers/model_request.zig");
const models = @import("../../providers/models.zig");
const loop = @import("../../loop.zig");
const registry_mod = @import("../../registry/registry.zig");
const transcript_mod = @import("../../transcript.zig");
const app = @import("../../app.zig");
const expert_persona = @import("../../expert_persona.zig");
const deepseek_client = @import("../../providers/deepseek/client.zig");
const TextBuffer = @import("../../text_buffer.zig").TextBuffer;
const IsolatedTmp = @import("../../test_support/tmp.zig").IsolatedTmp;
const cwdPathAlloc = @import("../../test_support/cwd.zig").cwdPathAlloc;

const compaction_tool_result_bytes = 64 * 1024;
const compaction_model_response_bytes = 40 * 1024;

const deepseek_large_context_call_response =
    "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{" ++
    "\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{" ++
    "\"id\":\"call_large_context\",\"type\":\"function\",\"function\":{" ++
    "\"name\":\"large_context\",\"arguments\":\"{}\"}}]}}]," ++
    "\"usage\":{\"prompt_tokens\":379,\"completion_tokens\":2}}";

const valid_compaction_summary =
    "## Goal\nContinue the recorded flow\n\n" ++
    "## Constraints & Preferences\n- Preserve exact replay identity\n\n" ++
    "## Progress\n### Done\n- [x] Read deterministic context\n\n" ++
    "### In Progress\n- [ ] Continue the next turn\n\n" ++
    "### Blocked\n- None\n\n" ++
    "## Key Decisions\n- The host owns compaction checkpoints\n\n" ++
    "## Next Steps\n1. Continue the flow\n\n" ++
    "## Critical Context\n- Stable entry IDs remain authoritative";

fn renderDeepSeekTextResponse(
    allocator: std.mem.Allocator,
    content: []const u8,
    prompt_tokens: u64,
) ![]u8 {
    var response = TextBuffer.init(allocator);
    errdefer response.deinit();
    const writer = response.writer();
    try writer.writeAll("{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{" ++
        "\"role\":\"assistant\",\"content\":");
    try std.json.Stringify.value(content, .{}, writer);
    try writer.writeAll("}}],\"usage\":{\"prompt_tokens\":");
    try writer.print("{d}", .{prompt_tokens});
    try writer.writeAll(",\"completion_tokens\":2}}");
    return response.toOwnedSlice();
}

fn largeContextExecute(
    allocator: std.mem.Allocator,
    _: []const []const u8,
) anyerror!registry_mod.ToolResult {
    const result = try allocator.alloc(u8, compaction_tool_result_bytes);
    @memset(result, 'x');
    return .{ .ok = true, .llm_text = result };
}

const large_context_tool: registry_mod.ToolDef = .{
    .name = "large_context",
    .label = "Large context",
    .description = "Return deterministic context for compaction coverage",
    .effect = .analyze,
    .context_policy = .exact,
    .model_exposure = .visible,
    .input_schema = "{}",
    .decode_json = registry_mod.helpers.decodeNoArgs,
    .execute = largeContextExecute,
};

const deterministic_handler =
    "function handler(req: Request): Proof<Response, \"deterministic\"> {\n" ++
    "    return Response.json({ ok: true });\n" ++
    "}\n";

fn renderProposeChangeSetResponse(
    allocator: std.mem.Allocator,
    content: []const u8,
) ![]u8 {
    var arguments = TextBuffer.init(allocator);
    defer arguments.deinit();
    try std.json.Stringify.value(.{
        .changes = &.{.{
            .file = "handler.ts",
            .content = content,
        }},
    }, .{}, arguments.writer());

    var response = TextBuffer.init(allocator);
    errdefer response.deinit();
    const writer = response.writer();
    try writer.writeAll("{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\"," ++
        "\"content\":null,\"tool_calls\":[{\"id\":\"call_edit\",\"type\":\"function\",\"function\":" ++
        "{\"name\":\"propose_change_set\",\"arguments\":");
    try std.json.Stringify.value(arguments.written(), .{}, writer);
    try writer.writeAll("}}]}}],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}");
    return response.toOwnedSlice();
}

fn deterministicEditSteps(allocator: std.mem.Allocator) ![]const []const u8 {
    const propose_change_set_response = try renderProposeChangeSetResponse(allocator, deterministic_handler);
    const steps = try allocator.alloc([]const u8, 1);
    steps[0] = try cassette_record.serializeCassette(allocator, propose_change_set_response, .{
        .provider = .deepseek,
        .scenario = "recorder-edit-flow",
        .stream = false,
        .model = deepseek_client.default_model,
    });
    return steps;
}

const ProgressProbe = struct {
    events: std.ArrayList(recorder_mod.ProgressEvent) = .empty,

    fn observer(self: *ProgressProbe) recorder_mod.ProgressObserver {
        return .{ .context = self, .on_event = onEvent };
    }

    fn onEvent(context: *anyopaque, event: recorder_mod.ProgressEvent) void {
        const self: *ProgressProbe = @ptrCast(@alignCast(context));
        self.events.append(testing.allocator, event) catch @panic("progress probe allocation failed");
    }

    fn deinit(self: *ProgressProbe) void {
        self.events.deinit(testing.allocator);
    }
};

test "simulator recorder appends metadata-only response diagnostics" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try cwdPathAlloc(testing.allocator);
    defer testing.allocator.free(cwd);
    const diagnostics_path = try std.fs.path.resolve(testing.allocator, &.{
        cwd,
        ".zig-cache",
        "tmp",
        tmp.sub_path[0..],
        "local-response-diagnostics.jsonl",
    });
    defer testing.allocator.free(diagnostics_path);
    var probe: ProgressProbe = .{};
    defer probe.deinit();

    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "diagnostic-case",
        .evidence_class = .deterministic_harness,
        .provider = .local,
        .model = "diagnostic-model",
        .diagnostics_path = diagnostics_path,
        .progress = probe.observer(),
        .workspace_allowlist = &.{},
    });
    defer recorder.deinit();

    var sink = recorder.captureSink();
    sink.recordDiagnostics(.{
        .provider = .local,
        .model = "diagnostic-model",
    }, .{
        .latency_ms = 1234,
        .finish_reason = .stop,
        .completion_tokens = 0,
        .field_presence = .{
            .choices = true,
            .first_choice = true,
            .finish_reason = true,
            .message = true,
            .content = true,
            .reasoning = true,
            .usage = true,
            .completion_tokens = true,
        },
        .parser_warnings = &.{ .content_null, .assistant_output_missing },
        .failure = error.EmptyResponse,
    });
    sink.recordDiagnostics(.{
        .provider = .local,
        .model = "diagnostic-model",
    }, .{
        .latency_ms = 9,
        .http_status = 429,
        .finish_reason = null,
        .completion_tokens = null,
        .field_presence = .{},
        .parser_warnings = &.{.transport_failed},
        .failure = error.LocalServerUnavailable,
    });

    const bytes = try zts.file_io.readFile(testing.allocator, diagnostics_path, 64 * 1024);
    defer testing.allocator.free(bytes);
    const first_end = std.mem.findScalar(u8, bytes, '\n') orelse return error.TestUnexpectedResult;
    const second_start = first_end + 1;
    const second_end_rel = std.mem.findScalar(u8, bytes[second_start..], '\n') orelse
        return error.TestUnexpectedResult;
    const second_end = second_start + second_end_rel;
    try testing.expectEqual(bytes.len, second_end + 1);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        testing.allocator,
        bytes[0..first_end],
        .{},
    );
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqual(@as(i64, 1), root.get("v").?.integer);
    try testing.expectEqualStrings("diagnostic-case", root.get("case_name").?.string);
    try testing.expectEqualStrings("local", root.get("provider").?.string);
    try testing.expectEqualStrings("diagnostic-model", root.get("model").?.string);
    try testing.expectEqual(@as(i64, 0), root.get("attempt_index").?.integer);
    try testing.expectEqual(@as(i64, 1234), root.get("latency_ms").?.integer);
    try testing.expectEqualStrings("stop", root.get("finish_reason").?.string);
    try testing.expectEqual(@as(i64, 0), root.get("completion_tokens").?.integer);
    try testing.expect(root.get("field_presence").?.object.get("reasoning").?.bool);
    try testing.expectEqualStrings("content_null", root.get("parser_warnings").?.array.items[0].string);
    try testing.expectEqualStrings("EmptyResponse", root.get("error_name").?.string);
    try testing.expect(std.mem.find(u8, bytes[second_start..second_end], "\"attempt_index\":1") != null);
    try testing.expect(std.mem.find(u8, bytes[second_start..second_end], "\"http_status\":429") != null);
    try testing.expect(std.mem.find(u8, bytes[second_start..second_end], "\"transport_failed\"") != null);
    try testing.expectEqual(@as(usize, 2), probe.events.items.len);
    switch (probe.events.items[0]) {
        .model_call_failed => |failed| {
            try testing.expectEqual(@as(usize, 0), failed.attempt_index);
            try testing.expectEqual(@as(?u16, null), failed.http_status);
            try testing.expectEqual(error.EmptyResponse, failed.failure);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (probe.events.items[1]) {
        .model_call_failed => |failed| {
            try testing.expectEqual(@as(usize, 1), failed.attempt_index);
            try testing.expectEqual(@as(?u16, 429), failed.http_status);
            try testing.expectEqual(error.LocalServerUnavailable, failed.failure);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "local client failure records diagnostics through the flow recorder" {
    const response_body =
        "{\"system_fingerprint\":\"0.31.3-fixture\"," ++
        "\"choices\":[{\"finish_reason\":\"stop\",\"message\":{" ++
        "\"reasoning\":\"private chain\",\"content\":null}}]," ++
        "\"usage\":{\"completion_tokens\":0}}";
    var server = try cassette_record.LocalHttpServer.init(
        testing.allocator,
        response_body,
        "application/json",
    );
    try server.start();
    errdefer server.join() catch {};
    const base_url = try server.url(testing.allocator, "");
    defer testing.allocator.free(base_url);

    var tree = try IsolatedTmp.init(testing.allocator, "local-response-diagnostics");
    defer tree.cleanup(testing.allocator);
    try tree.mkdir(testing.allocator, "workspace");
    const workspace_abs = try tree.childPath(testing.allocator, "workspace");
    defer testing.allocator.free(workspace_abs);
    const diagnostics_path = try tree.childPath(testing.allocator, "diagnostics.jsonl");
    defer testing.allocator.free(diagnostics_path);

    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "local-empty-response",
        .evidence_class = .deterministic_harness,
        .provider = .local,
        .model = "diagnostic-model",
        .diagnostics_path = diagnostics_path,
        .workspace_allowlist = &.{},
    });
    defer recorder.deinit();
    try recorder.captureInitialWorkspace(workspace_abs);
    try recorder.beginTurn("private user source", 0, .approve);
    var sink = recorder.captureSink();
    var client = local_client.Client.initWithCapture(.{
        .system_prompt = "private system prompt",
        .model = "diagnostic-model",
        .base_url = base_url,
    }, &sink);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(testing.allocator);
    try transcript.append(testing.allocator, .{ .user_text = "private user source" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(
        local_client.ClientError.EmptyResponse,
        client.sendTurn(arena.allocator(), &transcript, null),
    );
    try server.join();

    const bytes = try zts.file_io.readFile(testing.allocator, diagnostics_path, 64 * 1024);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "private user source") == null);
    try testing.expect(std.mem.find(u8, bytes, "private system prompt") == null);
    try testing.expect(std.mem.find(u8, bytes, "private chain") == null);
    try testing.expect(std.mem.find(u8, bytes, "\"latency_ms\":") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"finish_reason\":\"stop\"") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"completion_tokens\":0") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"content\":true") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"reasoning\":true") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"assistant_output_missing\"") != null);
    try testing.expect(std.mem.find(u8, bytes, "\"error_name\":\"EmptyResponse\"") != null);
}

const CapturingClient = struct {
    config: model_request.Config,
    capture: *capture_sink.CaptureSink,
    large_model_text: []const u8,
    normal_cursor: usize = 0,
    summary_calls: usize = 0,

    const normal_response_count: usize = 3;
    const ResponsePlan = union(enum) {
        fixed: []const u8,
        text: []const u8,
    };

    fn requestWithConfig(
        self: *CapturingClient,
        arena: std.mem.Allocator,
        config: model_request.Config,
        transcript: *const transcript_mod.Transcript,
        extra_user_text: ?[]const u8,
        plan: ResponsePlan,
    ) !loop.ModelCallResult {
        var snapshot = try model_request.createSnapshot(arena, .{
            .config = config,
            .transcript = transcript,
            .extra_user_text = extra_user_text,
        });
        defer snapshot.deinit(arena);
        _ = try model_client.prepareSnapshot(arena, &snapshot);
        const raw_response = switch (plan) {
            .fixed => |response| response,
            .text => |content| try renderDeepSeekTextResponse(
                arena,
                content,
                snapshot.budget.?.tokens.total,
            ),
        };
        try self.capture.record(&snapshot, raw_response);
        const bytes = try cassette_record.serializeCassette(arena, raw_response, .{
            .provider = .deepseek,
            .scenario = "recorded-two-turn",
            .stream = false,
            .model = config.model,
        });
        const cassette = try cassette_client.loadCassetteFromBytes(arena, bytes, null);
        return cassette_client.replay(arena, cassette);
    }

    fn requestFn(
        context: *anyopaque,
        arena: std.mem.Allocator,
        transcript: *const transcript_mod.Transcript,
        extra_user_text: ?[]const u8,
    ) anyerror!loop.ModelCallResult {
        const self: *CapturingClient = @ptrCast(@alignCast(context));
        const plan: ResponsePlan = switch (self.normal_cursor) {
            0 => .{ .fixed = deepseek_large_context_call_response },
            1 => .{ .text = self.large_model_text },
            2 => .{ .text = "hello world" },
            else => return error.CassetteSequenceExhausted,
        };
        const result = try self.requestWithConfig(
            arena,
            self.config,
            transcript,
            extra_user_text,
            plan,
        );
        self.normal_cursor += 1;
        return result;
    }

    fn asModelClient(self: *CapturingClient) loop.ModelClient {
        return .{ .context = self, .request_fn = requestFn };
    }

    fn summarizeFn(
        context: *anyopaque,
        arena: std.mem.Allocator,
        request: compaction.SummaryRequest,
    ) anyerror!compaction.SummaryResponse {
        const self: *CapturingClient = @ptrCast(@alignCast(context));
        var transcript: transcript_mod.Transcript = .{};
        defer transcript.deinit(arena);
        try transcript.append(arena, .{ .user_text = request.user_prompt });
        var config = self.config;
        config.system_prompt = request.system_prompt;
        config.tools_json = null;
        config.max_output_tokens = request.max_output_tokens;
        config.purpose = .summarization;
        config.cache_policy = .disabled;
        const result = try self.requestWithConfig(
            arena,
            config,
            &transcript,
            null,
            .{ .text = valid_compaction_summary },
        );
        self.summary_calls += 1;
        return .{ .response = result.reply.response, .usage = result.usage };
    }

    fn asSummarizer(self: *CapturingClient) compaction.Summarizer {
        return .{ .context = self, .summarize_fn = summarizeFn };
    }
};

const StepCapturingClient = struct {
    config: model_request.Config,
    capture: *capture_sink.CaptureSink,
    steps: []const []const u8,
    cursor: usize = 0,

    fn requestFn(
        context: *anyopaque,
        arena: std.mem.Allocator,
        transcript: *const transcript_mod.Transcript,
        extra_user_text: ?[]const u8,
    ) anyerror!loop.ModelCallResult {
        const self: *StepCapturingClient = @ptrCast(@alignCast(context));
        if (self.cursor >= self.steps.len) return error.CassetteSequenceExhausted;
        var snapshot = try model_request.createSnapshot(arena, .{
            .config = self.config,
            .transcript = transcript,
            .extra_user_text = extra_user_text,
        });
        defer snapshot.deinit(arena);
        _ = try model_client.prepareSnapshot(arena, &snapshot);
        const cassette = try cassette_client.loadCassetteFromBytes(arena, self.steps[self.cursor], null);
        try self.capture.record(&snapshot, cassette.body);
        const result = try cassette_client.replay(arena, cassette);
        self.cursor += 1;
        return result;
    }

    fn asModelClient(self: *StepCapturingClient) loop.ModelClient {
        return .{ .context = self, .request_fn = requestFn };
    }
};

test "simulator recorder validates and owns workspace capture allowlist" {
    try testing.expectError(error.UnsafePath, recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "unsafe-workspace-path",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{"../handler.ts"},
    }));
    try testing.expectError(error.DuplicateWorkspacePath, recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "duplicate-workspace-path",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{ "handler.ts", "handler.ts" },
    }));

    var mutable_path = "handler.ts".*;
    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "owned-workspace-path",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{mutable_path[0..]},
    });
    defer recorder.deinit();
    mutable_path = "ignored.ts".*;
    try testing.expectEqualStrings("handler.ts", recorder.options.workspace_allowlist[0]);
}

test "simulator recorder rejects undeclared credential file before workspace reads" {
    var tree = try IsolatedTmp.init(testing.allocator, "flow-recorder-allowlist");
    defer tree.cleanup(testing.allocator);
    try tree.mkdir(testing.allocator, "workspace");
    try tree.writeFile(testing.allocator, "workspace/handler.ts", "allowed\n");
    try tree.writeFile(
        testing.allocator,
        "workspace/service-account-credentials.json",
        "{\"token\":\"must-not-be-captured\"}\n",
    );
    const workspace_path = try tree.childPath(testing.allocator, "workspace");
    defer testing.allocator.free(workspace_path);
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const workspace_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(
        io_backend.io(),
        workspace_path,
        testing.allocator,
    );
    defer testing.allocator.free(workspace_abs);

    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "undeclared-credential",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{"handler.ts"},
    });
    defer recorder.deinit();
    try testing.expectError(error.UndeclaredWorkspacePath, recorder.captureInitialWorkspace(workspace_abs));
    try testing.expectEqual(@as(usize, 0), recorder.initial_workspace.items.len);
    try testing.expectEqual(@as(usize, 0), recorder.fixtures.items.len);
}

test "simulator recorder skips agent scratch but still refuses undeclared source" {
    // `.zttp/` is tool-owned state, not case source. Skipping it must not weaken
    // the refusal for a real file the case never declared.
    var tree = try IsolatedTmp.init(testing.allocator, "flow-recorder-scratch");
    defer tree.cleanup(testing.allocator);
    try tree.mkdir(testing.allocator, "workspace");
    try tree.writeFile(testing.allocator, "workspace/handler.ts", "allowed\n");
    try tree.mkdir(testing.allocator, "workspace/.zttp");
    try tree.mkdir(testing.allocator, "workspace/.zttp/witnesses");
    try tree.mkdir(testing.allocator, "workspace/.zttp/witnesses/f0812d0e79287bb9");
    try tree.writeFile(
        testing.allocator,
        "workspace/.zttp/witnesses/f0812d0e79287bb9/handler.path",
        "witness state\n",
    );
    const workspace_path = try tree.childPath(testing.allocator, "workspace");
    defer testing.allocator.free(workspace_path);
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const workspace_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(
        io_backend.io(),
        workspace_path,
        testing.allocator,
    );
    defer testing.allocator.free(workspace_abs);

    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "agent-scratch",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{"handler.ts"},
    });
    defer recorder.deinit();
    try recorder.captureInitialWorkspace(workspace_abs);
    try testing.expectEqual(@as(usize, 1), recorder.initial_workspace.items.len);
    try testing.expectEqualStrings("handler.ts", recorder.initial_workspace.items[0].path);
    for (recorder.fixtures.items) |fixture| {
        try testing.expect(std.mem.find(u8, fixture.path, ".zttp") == null);
    }

    // A sibling source file the case did not declare is still refused, so the
    // skip covers scratch only.
    try tree.writeFile(testing.allocator, "workspace/helper.ts", "undeclared\n");
    var strict = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "agent-scratch-strict",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = "deepseek-v4-flash",
        .workspace_allowlist = &.{"handler.ts"},
    });
    defer strict.deinit();
    try testing.expectError(
        error.UndeclaredWorkspacePath,
        strict.captureInitialWorkspace(workspace_abs),
    );
}

test "simulator recorder promotes and replays a compacted two-Turn flow" {
    var tree = try IsolatedTmp.init(testing.allocator, "flow-recorder");
    defer tree.cleanup(testing.allocator);
    try tree.mkdir(testing.allocator, "workspace");
    try tree.mkdir(testing.allocator, "case");
    try tree.mkdir(testing.allocator, "inspect");
    try tree.writeFile(testing.allocator, "workspace/handler.ts", "keep exact bytes\n");

    const workspace_path = try tree.childPath(testing.allocator, "workspace");
    defer testing.allocator.free(workspace_path);
    const case_path = try tree.childPath(testing.allocator, "case");
    defer testing.allocator.free(case_path);
    const inspect_path = try tree.childPath(testing.allocator, "inspect");
    defer testing.allocator.free(inspect_path);
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const workspace_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(
        io_backend.io(),
        workspace_path,
        testing.allocator,
    );
    defer testing.allocator.free(workspace_abs);
    const case_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(
        io_backend.io(),
        case_path,
        testing.allocator,
    );
    defer testing.allocator.free(case_abs);

    var registry: registry_mod.Registry = .{};
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, large_context_tool);
    var tools_buffer = TextBuffer.init(testing.allocator);
    defer tools_buffer.deinit();
    try deepseek_client.writeToolsArray(tools_buffer.writer(), &registry);
    const request_config: model_request.Config = .{
        .provider = .deepseek,
        .stream = false,
        .model = "deepseek-v4-flash",
        .max_output_tokens = 8192,
        .system_prompt = "persona",
        .tools_json = tools_buffer.written(),
    };
    const large_model_text = try testing.allocator.alloc(u8, compaction_model_response_bytes);
    defer testing.allocator.free(large_model_text);
    @memset(large_model_text, 'y');
    var progress_probe: ProgressProbe = .{};
    defer progress_probe.deinit();
    var recorder = try recorder_mod.Recorder.init(testing.allocator, .{
        .case_name = "recorded-two-turn",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = request_config.model,
        .progress = progress_probe.observer(),
        .workspace_allowlist = &.{"handler.ts"},
    });
    defer recorder.deinit();
    try recorder.captureInitialWorkspace(workspace_abs);
    var sink = recorder.captureSink();
    var client = CapturingClient{
        .config = request_config,
        .capture = &sink,
        .large_model_text = large_model_text,
    };
    const selected_model = try models.resolveForProvider(.deepseek, request_config.model);
    var session = agent.AgentSession.initControlled(testing.allocator, selected_model, request_config);
    defer session.deinit(testing.allocator);
    var controller: agent_admission.RequestController = .{
        .allocator = testing.allocator,
        .session = &session,
        .raw_client = client.asModelClient(),
        .summarizer = client.asSummarizer(),
    };
    const transcript = &session.transcript;

    for ([_][]const u8{ "hello", "again" }, 0..) |prompt, turn_index| {
        try recorder.beginTurn(prompt, transcript.len(), .approve);
        const result = try loop.runTurnWith(
            testing.allocator,
            controller.asModelClient(),
            &registry,
            transcript,
            prompt,
            .{ .workspace_root = workspace_abs, .turn_timeout_ms = 0 },
        );
        try recorder.finishTurn(result, transcript);
        if (turn_index == 0) try recorder.captureTurnWorkspace(workspace_abs);
    }
    try recorder.captureExpectedWorkspace(workspace_abs);
    try testing.expectEqual(@as(usize, CapturingClient.normal_response_count), client.normal_cursor);
    try testing.expectEqual(@as(usize, 1), client.summary_calls);
    try testing.expect(transcript.projection != null);

    const expected_purposes = [_]model_request.Purpose{
        .normal,
        .normal,
        .summarization,
        .normal,
    };
    const expected_turns = [_]u32{ 0, 0, 1, 1 };
    const expected_turn_calls = [_]u32{ 0, 1, 0, 1 };
    try testing.expectEqual(expected_purposes.len, progress_probe.events.items.len);
    for (progress_probe.events.items, 0..) |event, index| switch (event) {
        .model_call_completed => |completed| {
            try testing.expectEqual(index, completed.global_call_index);
            try testing.expectEqual(expected_turns[index], completed.turn_index);
            try testing.expectEqual(expected_turn_calls[index], completed.turn_call_index);
            try testing.expectEqual(expected_purposes[index], completed.purpose);
            if (completed.purpose == .normal) {
                try testing.expectEqual(request_config.max_output_tokens, completed.output_limit_tokens);
            }
            try testing.expect(completed.estimated_input_tokens >= completed.logical_input_tokens);
            try testing.expect(completed.reported_input_tokens > 0);
            // The first call replays the fixture response, which reports 379 prompt tokens.
            if (index == 0) try testing.expectEqual(@as(u64, 379), completed.reported_input_tokens);
            try testing.expectEqual(completed.reported_input_tokens, completed.logical_input_tokens);
            try testing.expectEqual(
                context_budget.InputObservationSource.provider_reported,
                completed.input_observation_source,
            );
            try testing.expectEqual(@as(u64, 2), completed.output_tokens);
            try testing.expect(completed.wire_bytes > 0);
        },
        .model_call_failed => return error.TestUnexpectedResult,
    };

    var mismatched_config = request_config;
    mismatched_config.system_prompt = "changed persona";
    try testing.expectError(
        error.ReplayMismatch,
        promotion.validateAndPromote(
            testing.allocator,
            &recorder,
            case_abs,
            inspect_path,
            &registry,
            mismatched_config,
        ),
    );
    // The failed validation keeps exactly one artifact, and it is under the
    // test tree, which the cleanup removes.
    var inspect_dir = try std.Io.Dir.openDirAbsolute(io_backend.io(), inspect_path, .{ .iterate = true });
    defer inspect_dir.close(io_backend.io());
    var kept = inspect_dir.iterate();
    try testing.expect((try kept.next(io_backend.io())) != null);
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try kept.next(io_backend.io()));
    var absent = artifact.loadCase(testing.allocator, case_abs);
    defer absent.deinit();
    switch (absent) {
        .failure => {},
        .available => return error.UnvalidatedFlowWasPromoted,
    }

    const flow_version = try promotion.validateAndPromote(
        testing.allocator,
        &recorder,
        case_abs,
        inspect_path,
        &registry,
        request_config,
    );

    var loaded = artifact.loadCase(testing.allocator, case_abs);
    defer loaded.deinit();
    switch (loaded) {
        .failure => return error.ExpectedRecordedFlow,
        .available => |*flow_case| {
            try testing.expect(flow_case.flow_version.eql(flow_version));
            try testing.expectEqual(@as(usize, 2), flow_case.manifest.turns.len);
            try testing.expectEqual(
                @as(?bool, false),
                flow_case.manifest.turns[0].raw_first_draft_veto_pass,
            );
            try testing.expectEqual(@as(?bool, false), flow_case.manifest.turns[0].first_attempt_green);
            try testing.expectEqual(expected_purposes.len, flow_case.trace.model_calls.len);
            var stored_projection_cut = false;
            for (flow_case.trace.model_calls) |checkpoint| {
                try testing.expect(checkpoint.request_budget != null);
                try testing.expect((checkpoint.normalized_input_tokens orelse 0) > 0);
                try testing.expect(checkpoint.request_budget.?.bytes.wire > 0);
                stored_projection_cut = stored_projection_cut or
                    checkpoint.projection_first_kept_entry_id != null;
            }
            try testing.expect(stored_projection_cut);
            // Each stored checkpoint agrees with the live event for the same call.
            for (flow_case.trace.model_calls, progress_probe.events.items) |checkpoint, event| switch (event) {
                .model_call_completed => |completed| {
                    try testing.expectEqual(@as(?u64, completed.reported_input_tokens), checkpoint.normalized_input_tokens);
                    try testing.expectEqual(completed.wire_bytes, checkpoint.request_budget.?.bytes.wire);
                },
                .model_call_failed => return error.TestUnexpectedResult,
            };
            var runner = runner_mod.Runner.init(testing.allocator, flow_case, &registry, request_config);
            const replay = try runner.run();
            try testing.expectEqual(@as(usize, 2), replay.turns);
            try testing.expect(replay.complete_consumption);
            try testing.expectEqual(flow_case.trace.model_calls.len, replay.model_calls);
            try testing.expectEqual(replay.expected_model_calls, replay.model_calls);
        },
    }
}

test "simulator recorder captures approved and denied real edit flows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const steps = try deterministicEditSteps(allocator);
    try testing.expectEqual(@as(usize, 1), steps.len);

    var registry = try app.buildRegistry(allocator);
    defer registry.deinit(allocator);
    const system_prompt = try expert_persona.buildSystemPrompt(allocator);
    var tools_buffer = TextBuffer.init(allocator);
    defer tools_buffer.deinit();
    try deepseek_client.writeToolsArray(tools_buffer.writer(), &registry);
    const request_config: model_request.Config = .{
        .provider = .deepseek,
        .stream = false,
        .model = deepseek_client.default_model,
        .max_output_tokens = 32_768,
        .system_prompt = system_prompt,
        .tools_json = tools_buffer.written(),
    };
    const prompt = "Create a handler in handler.ts that responds to GET /health with " ++
        "Response.json({ ok: true }). Keep it minimal and deterministic.";

    for ([_]artifact.ApprovalDecision{ .approve, .reject }) |decision| {
        var tree = try IsolatedTmp.init(allocator, "flow-edit-record");
        defer tree.cleanup(allocator);
        try tree.mkdir(allocator, "workspace");
        try tree.mkdir(allocator, "case");
        const workspace_path = try tree.childPath(allocator, "workspace");
        const case_path = try tree.childPath(allocator, "case");
        var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
        defer io_backend.deinit();
        const workspace_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(io_backend.io(), workspace_path, allocator);
        const case_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(io_backend.io(), case_path, allocator);

        const case_name = if (decision == .approve) "health-approved" else "health-denied";
        var recorder = try recorder_mod.Recorder.init(allocator, .{
            .case_name = case_name,
            .evidence_class = .deterministic_harness,
            .provider = .deepseek,
            .model = request_config.model,
            .workspace_allowlist = &.{"handler.ts"},
        });
        defer recorder.deinit();
        try recorder.captureInitialWorkspace(workspace_abs);
        var sink = recorder.captureSink();
        var client = StepCapturingClient{
            .config = request_config,
            .capture = &sink,
            .steps = steps,
        };
        var transcript: transcript_mod.Transcript = .{};
        defer transcript.deinit(allocator);
        try recorder.beginTurn(prompt, transcript.len(), decision);

        const saved_cwd = try cwdPathAlloc(allocator);
        try std.Io.Threaded.chdir(workspace_abs);
        const result = loop.runTurnWith(
            allocator,
            client.asModelClient(),
            &registry,
            &transcript,
            prompt,
            .{
                .workspace_root = ".",
                .max_attempts = loop.interactive_max_attempts,
                .approval_fn = recorder.approvalFn(),
                .turn_timeout_ms = 0,
            },
        ) catch |err| {
            try std.Io.Threaded.chdir(saved_cwd);
            return err;
        };
        try std.Io.Threaded.chdir(saved_cwd);
        try recorder.finishTurn(result, &transcript);
        if (decision == .approve) {
            const entry = &transcript.entries.items[transcript.entries.items.len - 2];
            const recorded_digest = try observation.applyReceiptDigest(allocator, entry);
            try testing.expect(recorded_digest.eql(recorder.apply_receipts.items[0].payload_sha256));
            switch (entry.*) {
                .verified_change_set => |*message| switch (message.ui_payload.?) {
                    .verified_change_set => |*receipt| {
                        const applied_at_unix_ms = receipt.applied_at_unix_ms;
                        receipt.applied_at_unix_ms +%= 1;
                        const timestamp_mutation = try observation.applyReceiptDigest(allocator, entry);
                        try testing.expect(recorded_digest.eql(timestamp_mutation));
                        receipt.applied_at_unix_ms = applied_at_unix_ms;

                        receipt.system_proven = !receipt.system_proven;
                        const stable_mutation = try observation.applyReceiptDigest(allocator, entry);
                        try testing.expect(!recorded_digest.eql(stable_mutation));
                        receipt.system_proven = !receipt.system_proven;
                    },
                    else => return error.TestFailed,
                },
                else => return error.TestFailed,
            }
        }
        try recorder.captureExpectedWorkspace(workspace_abs);
        _ = try recorder.promote(case_abs);

        var loaded = artifact.loadCase(allocator, case_abs);
        defer loaded.deinit();
        switch (loaded) {
            .failure => return error.ExpectedRecordedFlow,
            .available => |*flow_case| {
                try testing.expectEqual(@as(usize, 1), flow_case.manifest.approvals.len);
                try testing.expectEqual(decision, flow_case.manifest.approvals[0].decision);
                if (decision == .approve) {
                    try testing.expectEqual(artifact.TurnOutcome.approved, flow_case.manifest.turns[0].outcome);
                    try testing.expectEqual(@as(usize, 1), flow_case.manifest.expected_workspace.len);
                } else {
                    try testing.expectEqual(artifact.TurnOutcome.approval_denied, flow_case.manifest.turns[0].outcome);
                    try testing.expectEqual(@as(usize, 0), flow_case.manifest.expected_workspace.len);
                }
                if (decision == .approve) {
                    const receipts = @constCast(flow_case.trace.apply_receipts);
                    const original = receipts[0].payload_sha256;
                    receipts[0].payload_sha256 = artifact.Sha256Hex.fromBytes("tampered receipt");
                    var tampered_runner = runner_mod.Runner.init(allocator, flow_case, &registry, request_config);
                    try testing.expectError(error.ReplayMismatch, tampered_runner.run());
                    receipts[0].payload_sha256 = original;
                }
                var runner = runner_mod.Runner.init(allocator, flow_case, &registry, request_config);
                const replay = try runner.run();
                try testing.expectEqual(@as(usize, 1), replay.approvals);
            },
        }
    }
}

test "simulator runner preserves an approved edit into the next real Turn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const one_turn_steps = try deterministicEditSteps(allocator);
    try testing.expectEqual(@as(usize, 1), one_turn_steps.len);
    const second_handler =
        "function handler(req: Request): Proof<Response, \"deterministic\"> {\n" ++
        "    return Response.json({ ok: true, revision: 2 });\n" ++
        "}\n";
    const second_response = try renderProposeChangeSetResponse(allocator, second_handler);
    const steps = try allocator.alloc([]const u8, 2);
    steps[0] = one_turn_steps[0];
    steps[1] = try cassette_record.serializeCassette(allocator, second_response, .{
        .provider = .deepseek,
        .scenario = "recorder-edit-flow-second-turn",
        .stream = false,
        .model = deepseek_client.default_model,
    });

    var registry = try app.buildRegistry(allocator);
    defer registry.deinit(allocator);
    const system_prompt = try expert_persona.buildSystemPrompt(allocator);
    var tools_buffer = TextBuffer.init(allocator);
    defer tools_buffer.deinit();
    try deepseek_client.writeToolsArray(tools_buffer.writer(), &registry);
    const request_config: model_request.Config = .{
        .provider = .deepseek,
        .stream = false,
        .model = deepseek_client.default_model,
        .max_output_tokens = 32_768,
        .system_prompt = system_prompt,
        .tools_json = tools_buffer.written(),
    };
    const prompt = "Create a handler in handler.ts that responds to GET /health with " ++
        "Response.json({ ok: true }). Keep it minimal and deterministic.";

    var tree = try IsolatedTmp.init(allocator, "flow-two-edit-record");
    defer tree.cleanup(allocator);
    try tree.mkdir(allocator, "workspace");
    try tree.mkdir(allocator, "case");
    const workspace_path = try tree.childPath(allocator, "workspace");
    const case_path = try tree.childPath(allocator, "case");
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const workspace_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(io_backend.io(), workspace_path, allocator);
    const case_abs = try std.Io.Dir.realPathFileAbsoluteAlloc(io_backend.io(), case_path, allocator);

    var recorder = try recorder_mod.Recorder.init(allocator, .{
        .case_name = "health-two-turn",
        .evidence_class = .deterministic_harness,
        .provider = .deepseek,
        .model = request_config.model,
        .workspace_allowlist = &.{"handler.ts"},
    });
    defer recorder.deinit();
    try recorder.captureInitialWorkspace(workspace_abs);
    var sink = recorder.captureSink();
    var client = StepCapturingClient{
        .config = request_config,
        .capture = &sink,
        .steps = steps,
    };
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(allocator);
    const saved_cwd = try cwdPathAlloc(allocator);
    try std.Io.Threaded.chdir(workspace_abs);
    defer std.Io.Threaded.chdir(saved_cwd) catch {};
    for (0..2) |turn_index| {
        try recorder.beginTurn(prompt, transcript.len(), .approve);
        const result = try loop.runTurnWith(
            allocator,
            client.asModelClient(),
            &registry,
            &transcript,
            prompt,
            .{
                .workspace_root = ".",
                .max_attempts = loop.interactive_max_attempts,
                .approval_fn = recorder.approvalFn(),
                .turn_timeout_ms = 0,
            },
        );
        try recorder.finishTurn(result, &transcript);
        if (turn_index == 0) try recorder.captureTurnWorkspace(workspace_abs);
    }
    try std.Io.Threaded.chdir(saved_cwd);
    try recorder.captureExpectedWorkspace(workspace_abs);
    _ = try recorder.promote(case_abs);

    var loaded = artifact.loadCase(allocator, case_abs);
    defer loaded.deinit();
    switch (loaded) {
        .failure => return error.ExpectedRecordedFlow,
        .available => |*flow_case| {
            try testing.expectEqual(@as(usize, 2), flow_case.manifest.turns.len);
            try testing.expectEqual(@as(usize, 2), flow_case.trace.model_calls.len);
            try testing.expectEqual(@as(usize, 2), flow_case.manifest.approvals.len);
            var runner = runner_mod.Runner.init(allocator, flow_case, &registry, request_config);
            const replay = try runner.run();
            try testing.expectEqual(@as(usize, 2), replay.turns);
            try testing.expectEqual(@as(usize, 2), replay.model_calls);
        },
    }
}
