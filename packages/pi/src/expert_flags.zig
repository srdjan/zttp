//! The launch flags of `zttp expert`: the flag table, the parser, and its errors.

const std = @import("std");
const loop = @import("loop.zig");
const models_registry = @import("providers/models.zig");

pub const ExpertFlagTag = enum {
    yes,
    no_edit,
    no_session,
    no_persist_tool_output,
    no_context_files,
    resume_latest,
    fork,
    tools,
    session_id,
    gate_log,
    print,
    mode,
    model,
    provider,
};

pub const ExpertFlagRow = struct {
    name: []const u8,
    tag: ExpertFlagTag,
    takes_value: bool,
};

/// The expert launch flags. `parseExpertFlags` and `validateExpertArgs` both
/// read this table, so a new flag needs one row here and one switch arm in
/// `parseExpertFlags`.
pub const expert_flags = [_]ExpertFlagRow{
    .{ .name = "--yes", .tag = .yes, .takes_value = false },
    .{ .name = "--no-edit", .tag = .no_edit, .takes_value = false },
    .{ .name = "--no-session", .tag = .no_session, .takes_value = false },
    .{ .name = "--no-persist-tool-output", .tag = .no_persist_tool_output, .takes_value = false },
    .{ .name = "--no-context-files", .tag = .no_context_files, .takes_value = false },
    .{ .name = "--resume", .tag = .resume_latest, .takes_value = false },
    .{ .name = "--continue", .tag = .resume_latest, .takes_value = false },
    .{ .name = "--fork", .tag = .fork, .takes_value = true },
    .{ .name = "--tools", .tag = .tools, .takes_value = true },
    .{ .name = "--session-id", .tag = .session_id, .takes_value = true },
    .{ .name = "--gate-log", .tag = .gate_log, .takes_value = true },
    .{ .name = "--print", .tag = .print, .takes_value = true },
    .{ .name = "--mode", .tag = .mode, .takes_value = true },
    .{ .name = "--model", .tag = .model, .takes_value = true },
    .{ .name = "--provider", .tag = .provider, .takes_value = true },
};

pub const ExpertFlagHit = struct {
    row: ExpertFlagRow,
    /// The text after `=` in `--name=value`. Null when the token is the bare name.
    value: ?[]const u8,
};

/// Find the table row that a token names. A value flag also matches
/// `--name=value`. A bare flag matches only its exact name.
pub fn lookupExpertFlag(token: []const u8) ?ExpertFlagHit {
    for (expert_flags) |row| {
        if (std.mem.eql(u8, token, row.name)) return .{ .row = row, .value = null };
        if (row.takes_value and
            token.len > row.name.len and
            std.mem.startsWith(u8, token, row.name) and
            token[row.name.len] == '=')
        {
            return .{ .row = row, .value = token[row.name.len + 1 ..] };
        }
    }
    return null;
}

pub const ToolsPreset = enum { full, minimal };

fn parseToolsPreset(val: []const u8) !ToolsPreset {
    if (std.mem.eql(u8, val, "minimal")) return .minimal;
    if (std.mem.eql(u8, val, "full")) return .full;
    return error.UnsupportedToolsPreset;
}

pub fn flagErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.MutuallyExclusiveApprovalFlags => "error: --yes and --no-edit are mutually exclusive\n",
        error.MissingSessionId => "error: --session-id requires a value\n",
        error.MissingGateLogPath => "error: --gate-log requires a path value\n",
        error.MutuallyExclusiveResumeFlags => "error: --resume and --session-id are mutually exclusive\n",
        error.MissingPrintPrompt => "error: --print requires a value\n",
        error.MissingModeValue => "error: --mode requires a value (json)\n",
        error.UnsupportedMode => "error: --mode only accepts 'json'\n",
        error.JsonModeRequiresPrint => "error: --mode json requires --print <prompt>\n",
        error.MissingToolsPreset => "error: --tools requires a value (full, minimal)\n",
        error.UnsupportedToolsPreset => "error: --tools only accepts 'full' or 'minimal'\n",
        error.MissingForkSessionId => "error: --fork requires a session id value\n",
        error.MutuallyExclusiveForkFlags => "error: --fork is mutually exclusive with --resume, --continue, and --session-id\n",
        error.MissingModelValue => "error: --model requires a model id value\n",
        error.MissingProviderValue => "error: --provider requires local or deepseek\n",
        error.UnsupportedProvider => "error: --provider only accepts local or deepseek\n",
        error.UnknownModel => "error: --model has an unknown id; run /model in the expert REPL to list available models\n",
        else => "error: unexpected flag parse failure\n",
    };
}

/// Validate a `--model <id>` launch value against the same registry the
/// `/model` slash command uses, returning the canonical static id so it
/// outlives the session. An unknown id fails closed with `error.UnknownModel`.
fn resolveModelId(val: []const u8) ![]const u8 {
    const m = models_registry.findById(val) orelse return error.UnknownModel;
    return m.id;
}

fn setMode(out: *ExpertFlags, val: []const u8) !void {
    if (std.mem.eql(u8, val, "json")) {
        out.json_mode = true;
        return;
    }
    return error.UnsupportedMode;
}

/// Flags parsed from `zttp expert` argv. `policy == null` means the user
/// did not pass `--yes` or `--no-edit`; callers pick an appropriate default
/// (`.ask` for interactive, `.auto_reject` for `--print`).
pub const ExpertFlags = struct {
    policy: ?loop.ApprovalPolicy = null,
    no_session: bool = false,
    no_persist_tool_output: bool = false,
    /// Skip the AGENTS.md / CLAUDE.md project-context walk. System prompt
    /// still ships full persona + live snapshots; only the appended
    /// project-context section is suppressed.
    no_context_files: bool = false,
    session_id: ?[]const u8 = null,
    resume_latest: bool = false,
    fork_session_id: ?[]const u8 = null,
    print: ?[]const u8 = null,
    json_mode: bool = false,
    tools_preset: ToolsPreset = .full,
    /// Launch-scoped provider override (`local` or `deepseek`).
    provider: ?models_registry.Provider = null,
    /// Launch-time model override (`--model <id>`). Parsing resolves a canonical
    /// registry id; session construction then checks it against the resolved
    /// provider. Null keeps that provider's registry default.
    model: ?[]const u8 = null,
    /// Append one gate record per turn to this path. Null disables recording.
    gate_log: ?[]const u8 = null,
    /// Path of the running `zttp` executable. Set by the host, never by argv.
    /// The interactive session uses it to run the project suite before approval.
    zttp_binary: ?[]const u8 = null,
};

fn takeArg(i: *usize, argv: []const []const u8, missing: anyerror) ![]const u8 {
    i.* += 1;
    if (i.* >= argv.len) return missing;
    return argv[i.*];
}

/// Scan argv for the expert launch flags. Unknown `--*` tokens are ignored so
/// future slices can add their own without breaking this parser. `--yes` and
/// `--no-edit` together return an error so the caller can report a clear
/// diagnostic. Order-independent; repetition is idempotent.
pub fn parseExpertFlags(argv: []const []const u8) !ExpertFlags {
    var out: ExpertFlags = .{};
    var saw_yes = false;
    var saw_no_edit = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const hit = lookupExpertFlag(argv[i]) orelse continue;
        switch (hit.row.tag) {
            .yes => saw_yes = true,
            .no_edit => saw_no_edit = true,
            .no_session => out.no_session = true,
            .no_persist_tool_output => out.no_persist_tool_output = true,
            .no_context_files => out.no_context_files = true,
            .resume_latest => out.resume_latest = true,
            .fork => out.fork_session_id = hit.value orelse try takeArg(&i, argv, error.MissingForkSessionId),
            .tools => out.tools_preset = try parseToolsPreset(hit.value orelse try takeArg(&i, argv, error.MissingToolsPreset)),
            .session_id => out.session_id = hit.value orelse try takeArg(&i, argv, error.MissingSessionId),
            .gate_log => out.gate_log = hit.value orelse try takeArg(&i, argv, error.MissingGateLogPath),
            .print => out.print = hit.value orelse try takeArg(&i, argv, error.MissingPrintPrompt),
            .mode => try setMode(&out, hit.value orelse try takeArg(&i, argv, error.MissingModeValue)),
            .model => out.model = try resolveModelId(hit.value orelse try takeArg(&i, argv, error.MissingModelValue)),
            .provider => out.provider = models_registry.Provider.parsePublic(hit.value orelse try takeArg(&i, argv, error.MissingProviderValue)) orelse return error.UnsupportedProvider,
        }
    }
    if (saw_yes and saw_no_edit) return error.MutuallyExclusiveApprovalFlags;
    if (out.resume_latest and out.session_id != null) return error.MutuallyExclusiveResumeFlags;
    if (out.fork_session_id != null and out.resume_latest) return error.MutuallyExclusiveForkFlags;
    if (out.fork_session_id != null and out.session_id != null) return error.MutuallyExclusiveForkFlags;
    if (out.json_mode and out.print == null) return error.JsonModeRequiresPrint;
    if (saw_yes) {
        out.policy = .auto_approve;
    } else if (saw_no_edit) {
        out.policy = .auto_reject;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseExpertFlags: empty argv yields defaults" {
    const flags = try parseExpertFlags(&.{});
    try testing.expect(flags.policy == null);
    try testing.expectEqual(false, flags.no_session);
    try testing.expectEqual(false, flags.no_persist_tool_output);
}

test "parseExpertFlags: --yes yields auto_approve" {
    const argv = [_][]const u8{ "zts", "expert", "--yes" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(loop.ApprovalPolicy.auto_approve, flags.policy.?);
    try testing.expectEqual(false, flags.no_session);
    try testing.expectEqual(false, flags.no_persist_tool_output);
}

test "parseExpertFlags: --no-edit yields auto_reject" {
    const argv = [_][]const u8{ "zts", "expert", "--no-edit" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(loop.ApprovalPolicy.auto_reject, flags.policy.?);
}

test "parseExpertFlags: --no-session alone flips only that field" {
    const argv = [_][]const u8{ "zts", "expert", "--no-session" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.policy == null);
    try testing.expectEqual(true, flags.no_session);
    try testing.expectEqual(false, flags.no_persist_tool_output);
}

test "parseExpertFlags: --no-persist-tool-output alone flips only that field" {
    const argv = [_][]const u8{ "zts", "expert", "--no-persist-tool-output" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.policy == null);
    try testing.expectEqual(false, flags.no_session);
    try testing.expectEqual(true, flags.no_persist_tool_output);
}

test "parseExpertFlags: --yes --no-session --no-persist-tool-output combine" {
    const argv = [_][]const u8{ "zts", "expert", "--yes", "--no-session", "--no-persist-tool-output" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(loop.ApprovalPolicy.auto_approve, flags.policy.?);
    try testing.expectEqual(true, flags.no_session);
    try testing.expectEqual(true, flags.no_persist_tool_output);
}

test "parseExpertFlags: --yes + --no-edit still errors regardless of session flags" {
    const argv = [_][]const u8{ "zts", "expert", "--yes", "--no-session", "--no-edit" };
    try testing.expectError(error.MutuallyExclusiveApprovalFlags, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --no-context-files flips only that field" {
    const argv = [_][]const u8{ "zts", "expert", "--no-context-files" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.no_context_files);
    try testing.expectEqual(false, flags.no_session);
    try testing.expectEqual(false, flags.no_persist_tool_output);
}

test "parseExpertFlags: --no-context-files defaults to false" {
    const argv = [_][]const u8{ "zts", "expert" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(false, flags.no_context_files);
}

test "parseExpertFlags: --mode bogus still rejected" {
    const argv = [_][]const u8{ "zts", "expert", "--mode", "xml" };
    try testing.expectError(error.UnsupportedMode, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: unknown --frobnicate is ignored, defaults preserved" {
    const argv = [_][]const u8{ "zts", "expert", "--frobnicate" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.policy == null);
    try testing.expectEqual(false, flags.no_session);
    try testing.expectEqual(false, flags.no_persist_tool_output);
}

test "parseExpertFlags: repeated --no-session is idempotent" {
    const argv = [_][]const u8{ "zts", "expert", "--no-session", "--no-session" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.no_session);
    try testing.expect(flags.policy == null);
}

test "parseExpertFlags: --session-id <id> two-argv form captures value" {
    const argv = [_][]const u8{ "zts", "expert", "--session-id", "abc123" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.session_id != null);
    try testing.expectEqualStrings("abc123", flags.session_id.?);
    try testing.expectEqual(false, flags.resume_latest);
}

test "parseExpertFlags: --session-id=<id> one-argv form captures value" {
    const argv = [_][]const u8{ "zts", "expert", "--session-id=xyz" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.session_id != null);
    try testing.expectEqualStrings("xyz", flags.session_id.?);
}

test "parseExpertFlags: --session-id without a value errors" {
    const argv = [_][]const u8{ "zts", "expert", "--session-id" };
    try testing.expectError(error.MissingSessionId, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --resume alone sets the flag" {
    const argv = [_][]const u8{ "zts", "expert", "--resume" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.resume_latest);
    try testing.expect(flags.session_id == null);
}

test "parseExpertFlags: --resume + --session-id is an error" {
    const argv = [_][]const u8{ "zts", "expert", "--resume", "--session-id", "x" };
    try testing.expectError(error.MutuallyExclusiveResumeFlags, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --print \"hello\" captures prompt" {
    const argv = [_][]const u8{ "zts", "expert", "--print", "hello" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.print != null);
    try testing.expectEqualStrings("hello", flags.print.?);
    try testing.expectEqual(false, flags.json_mode);
}

test "parseExpertFlags: --print=hello inline form captures prompt" {
    const argv = [_][]const u8{ "zts", "expert", "--print=hello" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.print != null);
    try testing.expectEqualStrings("hello", flags.print.?);
}

test "parseExpertFlags: --print without a value errors MissingPrintPrompt" {
    const argv = [_][]const u8{ "zts", "expert", "--print" };
    try testing.expectError(error.MissingPrintPrompt, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --mode json without --print errors JsonModeRequiresPrint" {
    const argv = [_][]const u8{ "zts", "expert", "--mode", "json" };
    try testing.expectError(error.JsonModeRequiresPrint, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --mode json with --print sets json_mode" {
    const argv = [_][]const u8{ "zts", "expert", "--print", "x", "--mode", "json" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.json_mode);
    try testing.expect(flags.print != null);
}

test "parseExpertFlags: --mode=json inline form sets json_mode" {
    const argv = [_][]const u8{ "zts", "expert", "--print", "x", "--mode=json" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.json_mode);
}

test "parseExpertFlags: --mode bogus errors UnsupportedMode" {
    const argv = [_][]const u8{ "zts", "expert", "--print", "x", "--mode", "bogus" };
    try testing.expectError(error.UnsupportedMode, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --print + --yes combines policy with print" {
    const argv = [_][]const u8{ "zts", "expert", "--print", "hello", "--yes" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(loop.ApprovalPolicy.auto_approve, flags.policy.?);
    try testing.expect(flags.print != null);
    try testing.expectEqualStrings("hello", flags.print.?);
}

test "parseExpertFlags: --continue sets resume_latest like --resume" {
    const argv = [_][]const u8{ "zts", "expert", "--continue" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(true, flags.resume_latest);
    try testing.expect(flags.fork_session_id == null);
}

test "parseExpertFlags: --fork two-argv form captures id" {
    const argv = [_][]const u8{ "zts", "expert", "--fork", "abc123" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.fork_session_id != null);
    try testing.expectEqualStrings("abc123", flags.fork_session_id.?);
    try testing.expectEqual(false, flags.resume_latest);
}

test "parseExpertFlags: --fork=id inline form captures id" {
    const argv = [_][]const u8{ "zts", "expert", "--fork=xyz" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqualStrings("xyz", flags.fork_session_id.?);
}

test "parseExpertFlags: --fork without value errors MissingForkSessionId" {
    const argv = [_][]const u8{ "zts", "expert", "--fork" };
    try testing.expectError(error.MissingForkSessionId, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --fork + --resume errors MutuallyExclusiveForkFlags" {
    const argv = [_][]const u8{ "zts", "expert", "--fork", "x", "--resume" };
    try testing.expectError(error.MutuallyExclusiveForkFlags, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --fork + --session-id errors MutuallyExclusiveForkFlags" {
    const argv = [_][]const u8{ "zts", "expert", "--fork", "x", "--session-id", "y" };
    try testing.expectError(error.MutuallyExclusiveForkFlags, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --tools minimal sets preset" {
    const argv = [_][]const u8{ "zts", "expert", "--tools", "minimal" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(ToolsPreset.minimal, flags.tools_preset);
}

test "parseExpertFlags: --tools=full sets preset" {
    const argv = [_][]const u8{ "zts", "expert", "--tools=full" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(ToolsPreset.full, flags.tools_preset);
}

test "parseExpertFlags: --tools without value errors MissingToolsPreset" {
    const argv = [_][]const u8{ "zts", "expert", "--tools" };
    try testing.expectError(error.MissingToolsPreset, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --tools bad-value errors UnsupportedToolsPreset" {
    const argv = [_][]const u8{ "zts", "expert", "--tools", "quantum" };
    try testing.expectError(error.UnsupportedToolsPreset, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --model <id> two-argv form captures the canonical id" {
    const argv = [_][]const u8{ "zts", "expert", "--model", "deepseek-v4-pro" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.model != null);
    try testing.expectEqualStrings("deepseek-v4-pro", flags.model.?);
}

test "parseExpertFlags: --model=<id> inline form captures the canonical id" {
    const argv = [_][]const u8{ "zts", "expert", "--model=deepseek-v4-flash" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.model != null);
    try testing.expectEqualStrings("deepseek-v4-flash", flags.model.?);
}

test "parseExpertFlags: --model defaults to null when absent" {
    const argv = [_][]const u8{ "zts", "expert" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expect(flags.model == null);
}

test "parseExpertFlags: public provider names map to internal adapters" {
    const local = try parseExpertFlags(&.{ "--provider", "local" });
    try testing.expectEqual(models_registry.Provider.local, local.provider.?);
    const deepseek = try parseExpertFlags(&.{"--provider=deepseek"});
    try testing.expectEqual(models_registry.Provider.deepseek, deepseek.provider.?);
}

test "parseExpertFlags: provider rejects missing and unsupported values" {
    try testing.expectError(error.MissingProviderValue, parseExpertFlags(&.{"--provider"}));
    try testing.expectError(error.UnsupportedProvider, parseExpertFlags(&.{"--provider=anthropic"}));
    // The retired public names are refused with the same error as any unknown name.
    try testing.expectError(error.UnsupportedProvider, parseExpertFlags(&.{"--provider=claude"}));
    try testing.expectError(error.UnsupportedProvider, parseExpertFlags(&.{ "--provider", "openai" }));
}

test "parseExpertFlags: --model without a value errors MissingModelValue" {
    const argv = [_][]const u8{ "zts", "expert", "--model" };
    try testing.expectError(error.MissingModelValue, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --model with an unknown id errors UnknownModel" {
    const argv = [_][]const u8{ "zts", "expert", "--model", "gpt-9-turbo" };
    try testing.expectError(error.UnknownModel, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --model refuses the retired Claude and OpenAI ids" {
    try testing.expectError(error.UnknownModel, parseExpertFlags(&.{ "--model", "claude-sonnet-4-6" }));
    const argv = [_][]const u8{ "zts", "expert", "--model", "gpt-4o-mini" };
    try testing.expectError(error.UnknownModel, parseExpertFlags(argv[0..]));
}

test "parseExpertFlags: --gate-log captures a path" {
    const argv = [_][]const u8{ "--gate-log", "/tmp/gate.jsonl" };
    const flags = try parseExpertFlags(argv[0..]);
    try std.testing.expectEqualStrings("/tmp/gate.jsonl", flags.gate_log.?);
}

test "parseExpertFlags: gate_log defaults to null" {
    const flags = try parseExpertFlags(&.{});
    try std.testing.expect(flags.gate_log == null);
}

test "parseExpertFlags: a value flag takes a following --token as its value" {
    const argv = [_][]const u8{ "--session-id", "--yes" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqualStrings("--yes", flags.session_id.?);
    try testing.expectEqual(null, flags.policy);
}

test "parseExpertFlags: a bare flag with = matches no flag" {
    const argv = [_][]const u8{ "--yes=1", "--no-session=1" };
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqual(null, flags.policy);
    try testing.expectEqual(false, flags.no_session);
}

test "parseExpertFlags: --session-id= takes an empty value" {
    const argv = [_][]const u8{"--session-id="};
    const flags = try parseExpertFlags(argv[0..]);
    try testing.expectEqualStrings("", flags.session_id.?);
}
