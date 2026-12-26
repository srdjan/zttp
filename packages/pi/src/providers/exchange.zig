//! The model exchange that the DeepSeek and local clients share: request
//! snapshot, post, sanitize, capture, decode, and the diagnostics of each.

const std = @import("std");
const loop = @import("../loop.zig");
const http_errors = @import("http_errors.zig");
const transcript_mod = @import("../transcript.zig");
const model_request = @import("model_request.zig");
const capture_sink = @import("capture_sink.zig");
const chat_completions = @import("chat_completions.zig");
const propose_change_set = @import("propose_change_set.zig");
const response_fields = @import("response_fields.zig");
const response_sanitize = @import("response_sanitize.zig");

const ResponseInspection = response_sanitize.ResponseInspection;
const monotonicNowNs = response_sanitize.monotonicNowNs;
const elapsedMs = response_sanitize.elapsedMs;

/// What a post returns. A post that classifies its own HTTP failure returns
/// only `ok`. An `http_error` is classified here and its status is recorded.
pub const TransportResponse = union(enum) {
    ok: []const u8,
    http_error: struct {
        status_code: u16,
        body: []const u8,
    },
};

pub fn effectiveBaseUrl(raw: ?[]const u8, default_url: []const u8) []const u8 {
    const value = raw orelse return default_url;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return if (trimmed.len == 0) default_url else trimmed;
}

/// The caller validates `base_url` first.
pub fn endpointUrl(arena: std.mem.Allocator, base_url: []const u8, path: []const u8) ![]u8 {
    return arena.print("{s}{s}", .{ std.mem.trimEnd(u8, base_url, "/"), path });
}

/// Run one turn. `post_fn` takes `(arena, config, body)` and returns a
/// `TransportResponse`. `decode_fn` takes `(arena, request_digest, response,
/// rejection)` and may report a refused change set through `rejection`.
pub fn sendTurn(
    comptime provider: model_request.Provider,
    comptime reasoning_rule: response_sanitize.ReasoningRule,
    config: anytype,
    capture: ?*capture_sink.CaptureSink,
    arena: std.mem.Allocator,
    transcript: *const transcript_mod.Transcript,
    extra_user_text: ?[]const u8,
    comptime post_fn: anytype,
    comptime decode_fn: anytype,
) !loop.ModelCallResult {
    var snapshot = try model_request.createSnapshot(arena, .{
        .config = .{
            .provider = provider,
            .model = config.model,
            .max_output_tokens = config.max_tokens,
            .stream = false,
            .system_prompt = config.system_prompt,
            .tools_json = config.tools_json,
            .reserve_tokens = config.reserve_tokens,
            .purpose = config.purpose,
            .cache_policy = config.cache_policy,
        },
        .transcript = transcript,
        .extra_user_text = extra_user_text,
    });
    defer snapshot.deinit(arena);

    const request = try chat_completions.prepareSnapshot(arena, &snapshot);
    const diagnostics_enabled = if (capture) |sink| sink.diagnostics_fn != null else false;
    const diagnostics: Diagnostics = .{ .sink = capture, .provider = provider, .model = config.model };
    const started_ns = if (diagnostics_enabled) monotonicNowNs() else null;
    var inspection: ResponseInspection = .{};

    const transport_response = post_fn(arena, config, request.body) catch |err| {
        inspection.addWarning(.transport_failed);
        diagnostics.record(&inspection, elapsedMs(started_ns), .{ .failure = err });
        return err;
    };
    const raw_response = switch (transport_response) {
        .ok => |response_body| response_body,
        .http_error => |http_failure| {
            const err = http_errors.classify(http_failure.status_code, http_failure.body);
            inspection.addWarning(.transport_failed);
            diagnostics.record(&inspection, elapsedMs(started_ns), .{
                .http_status = http_failure.status_code,
                .failure = err,
            });
            return err;
        },
    };
    const latency_ms = elapsedMs(started_ns);
    const response = response_sanitize.parseSanitizedResponseWithInspection(
        arena,
        raw_response,
        if (diagnostics_enabled) &inspection else null,
        reasoning_rule,
    ) catch |err| {
        inspection.addWarning(.sanitizer_rejected_response);
        diagnostics.record(&inspection, latency_ms, .{ .failure = err });
        return err;
    };
    if (capture) |sink| {
        sink.record(&snapshot, response.bytes) catch |err| {
            inspection.addWarning(.capture_rejected_response);
            diagnostics.record(&inspection, latency_ms, .{ .failure = err });
            return err;
        };
    }
    var change_set_rejection: ?propose_change_set.RejectionShape = null;
    const result = decode_fn(arena, request.digest, response, &change_set_rejection) catch |err| {
        inspection.addWarning(.decoder_rejected_response);
        diagnostics.record(&inspection, latency_ms, .{
            .failure = err,
            .change_set_rejection = change_set_rejection,
        });
        return err;
    };
    diagnostics.record(&inspection, latency_ms, .{});
    return result;
}

const Diagnostics = struct {
    sink: ?*capture_sink.CaptureSink,
    provider: model_request.Provider,
    model: []const u8,

    const Outcome = struct {
        http_status: ?u16 = null,
        failure: ?anyerror = null,
        change_set_rejection: ?propose_change_set.RejectionShape = null,
    };

    fn record(
        self: Diagnostics,
        inspection: *const ResponseInspection,
        latency_ms: ?u64,
        outcome: Outcome,
    ) void {
        const sink = self.sink orelse return;
        sink.recordDiagnostics(.{ .provider = self.provider, .model = self.model }, .{
            .latency_ms = latency_ms,
            .http_status = outcome.http_status,
            .finish_reason = inspection.finish_reason,
            .completion_tokens = inspection.completion_tokens,
            .field_presence = inspection.field_presence,
            .parser_warnings = inspection.warningSlice(),
            .failure = outcome.failure,
            .change_set_rejection = outcome.change_set_rejection,
        });
    }
};

/// The first choice of a Chat Completions response.
pub const Choice = struct {
    finish_reason: ?[]const u8,
    /// Always an object.
    message: std.json.Value,
    content: ?[]const u8,
};

pub fn firstChoice(root: std.json.Value) !Choice {
    if (root != .object) return error.UnexpectedResponseShape;
    const choices_value = root.object.get("choices") orelse return error.UnexpectedResponseShape;
    if (choices_value != .array or choices_value.array.items.len == 0) return error.EmptyResponse;
    const choice = choices_value.array.items[0];
    if (choice != .object) return error.UnexpectedResponseShape;

    const finish_reason = try response_fields.optionalString(choice.object.get("finish_reason"));
    if (finish_reason) |reason| {
        if (std.mem.eql(u8, reason, "length")) return error.OutputTruncated;
        // "content_filter" and "insufficient_system_resource" end the reply on
        // partial text, so only a natural stop or a tool call may decode.
        if (!std.mem.eql(u8, reason, "stop") and !std.mem.eql(u8, reason, "tool_calls")) {
            return error.AbnormalFinish;
        }
    }
    const message = choice.object.get("message") orelse return error.UnexpectedResponseShape;
    if (message != .object) return error.UnexpectedResponseShape;
    return .{
        .finish_reason = finish_reason,
        .message = message,
        .content = try response_fields.optionalString(message.object.get("content")),
    };
}
