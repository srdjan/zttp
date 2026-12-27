//! Session startup for `AgentSession`: workspace crash recovery, receipt
//! reconciliation, launch identity, backend construction, and resume.

const std = @import("std");
const TextBuffer = @import("text_buffer.zig").TextBuffer;
const zts = @import("zts");
const project_config = @import("project_config");
const transcript_mod = @import("transcript.zig");
const registry_mod = @import("registry/registry.zig");
const local_client = @import("providers/local/client.zig");
const deepseek_client = @import("providers/deepseek/client.zig");
const settings_mod = @import("settings.zig");
const models_registry = @import("providers/models.zig");
const provider_selection = @import("providers/selection.zig");
const expert_persona = @import("expert_persona.zig");
const meta_bootstrap = @import("meta_bootstrap.zig");
const session_id_mod = @import("session/session_id.zig");
const session_paths = @import("session/paths.zig");
const session_events = @import("session/events.zig");
const protocol_identity = @import("session/protocol_identity.zig");
const reconstructor = @import("session/reconstructor.zig");
const project_context = @import("context/project_context.zig");
const change_transaction = @import("change_transaction.zig");
const ui_payload = @import("ui_payload.zig");
const agent = @import("agent.zig");

const Registry = registry_mod.Registry;
const Provider = models_registry.Provider;
const AgentSession = agent.AgentSession;
const SessionConfig = agent.SessionConfig;

/// The newest session of this workspace, read before the live session is torn down.
pub const PreparedResume = struct {
    session_id: []u8,
    meta: session_events.Meta,

    pub fn deinit(self: *PreparedResume, allocator: std.mem.Allocator) void {
        session_events.freeMeta(allocator, &self.meta);
        allocator.free(self.session_id);
        self.* = undefined;
    }
};

fn recoverWorkspaceSourcesBeforeBackend(allocator: std.mem.Allocator) !void {
    var workspace = try change_transaction.RecoveredWorkspace.acquire(allocator, ".");
    defer workspace.deinit();
}

fn receiptFromEntry(entry: *const transcript_mod.OwnedEntry) ?ui_payload.VerifiedChangeSetPayload {
    return switch (entry.*) {
        .verified_change_set => |message| if (message.ui_payload) |payload| switch (payload) {
            .verified_change_set => |receipt| receipt,
            else => null,
        } else null,
        else => null,
    };
}

pub fn transactionIdFromEntry(entry: *const transcript_mod.OwnedEntry) ?[]const u8 {
    const receipt = receiptFromEntry(entry) orelse return null;
    return receipt.transaction_id;
}

/// A transaction id repeats when the same change commits again after a
/// revert, so the id alone does not identify a commit. The id and the time of
/// application together do.
fn transcriptHasReceipt(session: *const AgentSession, receipt: ui_payload.VerifiedChangeSetPayload) bool {
    for (session.transcript.entries.items) |*entry| {
        const present = receiptFromEntry(entry) orelse continue;
        if (present.applied_at_unix_ms == receipt.applied_at_unix_ms and
            std.mem.eql(u8, present.transaction_id, receipt.transaction_id)) return true;
    }
    return false;
}

/// Appends the pending receipt unless the transcript already holds it.
fn appendRecoveredReceipt(
    allocator: std.mem.Allocator,
    session: *AgentSession,
    pending: change_transaction.PendingReceipt,
) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, pending.json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRecoveredChangeSetReceipt,
    };
    defer parsed.deinit();
    var payload = ui_payload.parse(allocator, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidRecoveredChangeSetReceipt,
    };
    var payload_owned = true;
    defer if (payload_owned) payload.deinit(allocator);
    const receipt = switch (payload) {
        .verified_change_set => |value| value,
        else => return error.InvalidRecoveredChangeSetReceipt,
    };
    if (!std.mem.eql(u8, receipt.transaction_id, &pending.transaction_id))
        return error.InvalidRecoveredChangeSetReceipt;
    if (transcriptHasReceipt(session, receipt)) return;
    const summary = try allocator.print("recovered verified change set: {d} source file{s} ({s})", .{
        receipt.changes.len,
        if (receipt.changes.len == 1) "" else "s",
        receipt.transaction_id,
    });
    errdefer allocator.free(summary);
    try session.transcript.appendOwned(allocator, .{ .verified_change_set = .{
        .llm_text = summary,
        .ui_payload = payload,
    } });
    payload_owned = false;
}

pub fn persistTranscriptTail(allocator: std.mem.Allocator, session: *AgentSession) !void {
    const entries = session.transcript.entries.items;
    while (session.last_persisted_len < entries.len) {
        try session.appendPersistedEntry(
            allocator,
            session.transcript.entryIdAt(session.last_persisted_len),
            &entries[session.last_persisted_len],
        );
        session.last_persisted_len += 1;
    }
}

/// Recover source state first, then make every committed receipt durable in the
/// current session before acknowledging it in the workspace journal. If the
/// journal append fails, the receipt remains pending and startup retries it.
pub fn reconcileWorkspaceReceipts(
    allocator: std.mem.Allocator,
    session: *AgentSession,
) !void {
    var workspace = try change_transaction.RecoveredWorkspace.acquire(allocator, ".");
    defer workspace.deinit();
    const pending = try workspace.pendingReceipts();
    defer {
        for (pending) |*receipt| receipt.deinit(allocator);
        allocator.free(pending);
    }
    for (pending) |receipt| {
        try appendRecoveredReceipt(allocator, session, receipt);
        if (session.events_path != null) try persistTranscriptTail(allocator, session);
        try workspace.markReceipted(&receipt.transaction_id);
    }
}

/// Resolve session identity, construct only that provider's backend, and,
/// unless `config.no_session` is true, materialize the on-disk session
/// directory and event persistence.
///
/// When `config.resume_latest` is set, the newest existing session for
/// this cwd is loaded and the transcript is replaced with a reconstruction
/// of its events log; the first subsequent turn runs in replay mode.
pub fn initFromEnvWithSessionConfig(
    allocator: std.mem.Allocator,
    registry: ?*const Registry,
    config: SessionConfig,
) !AgentSession {
    return initFromEnvWithPreparedResume(allocator, registry, config, null, null);
}

pub fn initFromEnvWithPreparedResume(
    allocator: std.mem.Allocator,
    registry: ?*const Registry,
    config: SessionConfig,
    prepared_resume: ?*const PreparedResume,
    transferred_writer: ?session_events.JournalWriter,
) !AgentSession {
    var writer_lease = transferred_writer;
    defer if (writer_lease) |*writer| writer.deinit();
    std.debug.assert(!(config.resume_latest and config.session_id != null));
    std.debug.assert(!(config.fork_session_id != null and config.resume_latest));
    std.debug.assert(!(config.fork_session_id != null and config.session_id != null));

    // Crash recovery is a workspace precondition, not a provider feature. Run
    // it before credentials, local-model readiness, project context, or session
    // materialization so no model can observe a partially applied change set.
    try recoverWorkspaceSourcesBeforeBackend(allocator);

    // Resolve the source session and read its identity before credential
    // validation, transport readiness, or any session-directory write.
    var stored = try resolveStoredSession(allocator, registry, config, prepared_resume);
    defer stored.deinit(allocator);

    const resolution: ?provider_selection.Resolution = if (config.model_free)
        null
    else
        try provider_selection.resolve(.{
            .launch_provider = config.provider,
            .launch_model = config.model,
            .stored = if (stored.meta()) |meta| .{
                .provider = meta.provider,
                .model = meta.model,
            } else null,
        });

    var session = try buildBackendSession(allocator, registry, config, resolution);
    errdefer session.deinit(allocator);

    const bootstrap_note: ?[]u8 = switch (session.backend) {
        .stub => null,
        .provider => try meta_bootstrap.buildFromCwd(allocator),
    };
    defer if (bootstrap_note) |note| allocator.free(note);

    if (config.no_session) {
        if (bootstrap_note) |note| {
            try ensureCurrentMetaBootstrap(allocator, &session, note, false);
        }
        try reconcileWorkspaceReceipts(allocator, &session);
        return session;
    }

    try materializeSession(allocator, &session, config, &stored, resolution, &writer_lease);
    if (bootstrap_note) |note| {
        try ensureCurrentMetaBootstrap(allocator, &session, note, true);
    }
    try reconcileWorkspaceReceipts(allocator, &session);
    return session;
}

/// The session that a launch continues or forks, and the identity of this launch.
const StoredSession = struct {
    protocol_hash: [64]u8,
    policy_hash: [64]u8,
    /// Owned. The session that the launch continues. Null for a new or forked
    /// session.
    resume_id: ?[]u8 = null,
    /// Owned. The metadata that this launch read from disk.
    read_meta: ?session_events.Meta = null,
    /// Borrowed. The metadata that the caller read before the launch.
    prepared_meta: ?*const session_events.Meta = null,

    /// Metadata of the continued or forked session.
    fn meta(self: *const StoredSession) ?*const session_events.Meta {
        if (self.prepared_meta) |prepared| return prepared;
        if (self.read_meta) |*read| return read;
        return null;
    }

    fn deinit(self: *StoredSession, allocator: std.mem.Allocator) void {
        if (self.resume_id) |id| allocator.free(id);
        if (self.read_meta) |*read| session_events.freeMeta(allocator, read);
        self.* = undefined;
    }
};

/// Find the source session and read its metadata. Fails when the metadata names
/// another protocol or policy than this launch. Writes nothing.
fn resolveStoredSession(
    allocator: std.mem.Allocator,
    registry: ?*const Registry,
    config: SessionConfig,
    prepared_resume: ?*const PreparedResume,
) !StoredSession {
    var stored: StoredSession = .{
        .protocol_hash = try protocol_identity.current(allocator, registry),
        .policy_hash = zts.policyHash(),
    };
    errdefer stored.deinit(allocator);

    if (config.resume_latest) {
        if (prepared_resume) |prepared| {
            stored.resume_id = try allocator.dupe(u8, prepared.session_id);
            stored.prepared_meta = &prepared.meta;
        } else if (try newestSessionId(allocator)) |id| {
            stored.resume_id = id;
            stored.read_meta = try readSessionMeta(allocator, id);
        }
    } else if (config.session_id) |source_id| {
        stored.read_meta = readSessionMeta(allocator, source_id) catch |err| switch (err) {
            error.FileNotFound => if (try sessionEventsExist(allocator, source_id))
                return error.MissingSessionMetadata
            else
                null,
            else => return err,
        };
        if (stored.read_meta != null) stored.resume_id = try allocator.dupe(u8, source_id);
    } else if (config.fork_session_id) |source_id| {
        stored.read_meta = try readSessionMeta(allocator, source_id);
    }

    if (stored.meta()) |meta| {
        if (!std.mem.eql(u8, meta.protocol_hash, &stored.protocol_hash) or
            !std.mem.eql(u8, meta.policy_hash, &stored.policy_hash))
        {
            return error.SessionProtocolMismatch;
        }
    }
    return stored;
}

/// The id of the newest session of this workspace. The caller owns it.
fn newestSessionId(allocator: std.mem.Allocator) !?[]u8 {
    const root = try session_paths.sessionRoot(allocator);
    defer allocator.free(root);
    const hash = try session_paths.cwdHashFull(allocator);
    const entries = try session_paths.listSessions(allocator, root, hash[0..]);
    defer {
        for (entries) |*entry| entry.deinit(allocator);
        allocator.free(entries);
    }
    if (entries.len == 0) return null;
    return try allocator.dupe(u8, entries[0].session_id);
}

/// Load the settings and the project context, then build the session with the
/// backend of the resolved provider. Writes nothing.
fn buildBackendSession(
    allocator: std.mem.Allocator,
    registry: ?*const Registry,
    config: SessionConfig,
    resolution: ?provider_selection.Resolution,
) !AgentSession {
    const loaded_settings = try loadSettings(allocator, resolution);

    // Load project context (AGENTS.md / CLAUDE.md) from cwd upward unless
    // the caller disabled it. Instruction failures propagate: launching with
    // an incomplete project contract would be less safe than refusing.
    const project_ctx: ?[]u8 = if (config.no_context_files)
        null
    else
        try project_context.loadFromCwdWithOptions(allocator, .{
            .per_file_cap = expert_persona.PROJECT_CONTEXT_CAP_BYTES,
            .total_cap = expert_persona.PROJECT_CONTEXT_CAP_BYTES,
        });
    defer if (project_ctx) |p| allocator.free(p);

    var session = try initBackend(allocator, registry, config.model_free, resolution, project_ctx);
    errdefer session.deinit(allocator);
    session.compaction_enabled = loaded_settings.compaction.enabled;
    session.compaction_settings = loaded_settings.compaction.core();
    switch (session.backend) {
        .stub => {},
        .provider => |*backend| backend.setReserveTokens(loaded_settings.compaction.reserve_tokens),
    }

    if (resolution) |resolved| {
        session.resolved_provider = resolved.provider;
        session.resolved_model = resolved.model;
        session.identity_override_disclosed = resolved.provider_overridden or resolved.model_overridden;
    }

    // Apply a --model launch override once, here, so every caller
    // (interactive REPL, --print) inherits it without each
    // having to remember a separate apply step. Also covers no_session sessions.
    if (resolution) |resolved| {
        switch (session.backend) {
            .stub => {},
            .provider => try session.setModel(allocator, resolved.model.id),
        }
    }
    return session;
}

/// The settings for the model of this launch. An invalid settings file is
/// reported on stderr and refused.
fn loadSettings(
    allocator: std.mem.Allocator,
    resolution: ?provider_selection.Resolution,
) !settings_mod.Settings {
    const settings_model = if (resolution) |resolved|
        resolved.model
    else
        models_registry.defaultForProvider(models_registry.default_provider);
    switch (try settings_mod.load(allocator, settings_model)) {
        .loaded => |value| return value,
        .invalid => |diagnostic_value| {
            var diagnostic = diagnostic_value;
            defer diagnostic.deinit(allocator);
            if (diagnostic.key) |key| {
                std.debug.print(
                    "invalid compaction settings at {s}: {s} ({s})\n",
                    .{ diagnostic.path, key, @tagName(diagnostic.issue) },
                );
            } else {
                std.debug.print(
                    "invalid compaction settings at {s}: {s}\n",
                    .{ diagnostic.path, @tagName(diagnostic.issue) },
                );
            }
            return error.InvalidCompactionSettingsFile;
        },
    }
}

/// Check the credential or the local server of the resolved provider, then
/// build its session. A model-free launch gets a stub.
fn initBackend(
    allocator: std.mem.Allocator,
    registry: ?*const Registry,
    model_free: bool,
    resolution: ?provider_selection.Resolution,
    project_ctx: ?[]const u8,
) !AgentSession {
    if (model_free) return AgentSession.initStub();
    // A null registry is the test-only seam for sessions that exercise
    // persistence and context loading without issuing model requests.
    const active_registry = registry orelse return AgentSession.initStub();
    const resolved = resolution orelse return error.NoActiveProvider;
    switch (resolved.provider) {
        .local => {
            const base_url = local_client.effectiveBaseUrl(project_config.envNonBlank("ZTTP_MLX_BASE_URL"));
            try local_client.checkReadiness(allocator, base_url, resolved.model.id);
            const system_prompt = try expert_persona.buildSystemPromptWithContext(allocator, project_ctx);
            defer allocator.free(system_prompt);
            const tools_json = try buildLocalToolsJson(allocator, active_registry);
            defer allocator.free(tools_json);
            return try AgentSession.initLocal(allocator, system_prompt, tools_json, base_url);
        },
        .deepseek => {
            const api_key = project_config.envNonBlank("DEEPSEEK_API_KEY") orelse return error.MissingDeepSeekCredential;
            const base_url = deepseek_client.effectiveBaseUrl(project_config.envNonBlank("DEEPSEEK_BASE_URL"));
            try deepseek_client.validateBaseUrl(base_url);
            const system_prompt = try expert_persona.buildSystemPromptWithContext(allocator, project_ctx);
            defer allocator.free(system_prompt);
            const tools_json = try buildDeepSeekToolsJson(allocator, active_registry);
            defer allocator.free(tools_json);
            return try AgentSession.initDeepSeek(
                allocator,
                api_key,
                system_prompt,
                tools_json,
                base_url,
            );
        },
    }
}

/// Create the session directory, claim its journal, bring in the transcript of a
/// resumed or forked session, and write the metadata.
fn materializeSession(
    allocator: std.mem.Allocator,
    session: *AgentSession,
    config: SessionConfig,
    stored: *const StoredSession,
    resolution: ?provider_selection.Resolution,
    writer_lease: *?session_events.JournalWriter,
) !void {
    session.persist_opts = .{ .no_persist_tool_output = config.no_persist_tool_output };

    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();
    const realpath = try std.Io.Dir.realPathFileAlloc(std.Io.Dir.cwd(), io, ".", allocator);
    defer allocator.free(realpath);

    const sid: []u8 = pick: {
        if (config.session_id) |id| break :pick try allocator.dupe(u8, id);
        if (stored.resume_id) |id| break :pick try allocator.dupe(u8, id);
        break :pick try session_id_mod.generate(allocator);
    };
    session.session_id = sid;

    const dir = try session_paths.sessionDir(allocator, sid);
    session.session_dir = dir;
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, dir);
    session.events_path = try std.fs.path.join(allocator, &.{ dir, "events.jsonl" });
    session.meta_path = try std.fs.path.join(allocator, &.{ dir, "meta.json" });
    const events_path = session.events_path orelse return error.MissingSessionPath;
    const meta_path = session.meta_path orelse return error.MissingSessionPath;
    // Claim the journal before publishing any session files. This prevents two
    // first launches with the same explicit ID from both creating or
    // truncating the journal.
    if (writer_lease.*) |writer| {
        session.journal_writer = writer;
        writer_lease.* = null;
    } else if (stored.resume_id != null) {
        session.journal_writer = try session_events.JournalWriter.openExisting(allocator, events_path);
    } else {
        session.journal_writer = try session_events.JournalWriter.open(allocator, events_path);
    }
    try session_paths.writeWorkspacePointer(allocator, dir, realpath);

    const persisted_provider = if (resolution) |resolved|
        resolved.provider.publicName()
    else if (stored.meta()) |meta|
        meta.provider
    else
        null;
    const persisted_model = if (resolution) |resolved|
        resolved.model.id
    else if (stored.meta()) |meta|
        meta.model
    else
        null;

    if (stored.resume_id != null) {
        try adoptJournalTranscript(allocator, session, events_path);
        session.replay_next_turn = true;

        const resume_meta = stored.meta() orelse return error.MissingSessionMetadata;
        restoreStoredApprovalPolicy(session, resume_meta);
        try session_events.writeMeta(allocator, meta_path, .{
            .session_id = resume_meta.session_id,
            .workspace_realpath = resume_meta.workspace_realpath,
            .created_at_unix_ms = resume_meta.created_at_unix_ms,
            .parent_id = resume_meta.parent_id,
            .policy_hash = &stored.policy_hash,
            .protocol_hash = &stored.protocol_hash,
            .approval_policy = resume_meta.approval_policy,
            .provider = persisted_provider,
            .model = persisted_model,
        });
        return;
    }

    if (config.fork_session_id) |fork_id| {
        const src_dir = try session_paths.sessionDir(allocator, fork_id);
        defer allocator.free(src_dir);
        const src_events = try std.fs.path.join(allocator, &.{ src_dir, "events.jsonl" });
        defer allocator.free(src_events);
        try session_events.copyJournal(allocator, src_events, events_path);
        const destination_writer = if (session.journal_writer) |*writer| writer else return error.MissingJournalWriter;
        try destination_writer.refresh(allocator, events_path);
        try adoptJournalTranscript(allocator, session, events_path);
    }
    try session_events.writeMeta(allocator, meta_path, .{
        .session_id = sid,
        .workspace_realpath = realpath,
        .created_at_unix_ms = zts.realtimeNowMs() catch 0,
        .parent_id = config.fork_session_id,
        .policy_hash = &stored.policy_hash,
        .protocol_hash = &stored.protocol_hash,
        .approval_policy = config.approval_policy_tag,
        .provider = persisted_provider,
        .model = persisted_model,
    });
}

/// Replace the transcript with the one that the journal at `events_path` holds.
fn adoptJournalTranscript(
    allocator: std.mem.Allocator,
    session: *AgentSession,
    events_path: []const u8,
) !void {
    const transcript = try reconstructor.reconstructTranscript(allocator, events_path, null);
    session.transcript.deinit(allocator);
    session.transcript = transcript;
    session.checkpoint_generation = @intFromBool(transcript.projection != null);
    session.last_persisted_len = transcript.len();
}

fn ensureCurrentMetaBootstrap(
    allocator: std.mem.Allocator,
    session: *AgentSession,
    note: []const u8,
    persist: bool,
) !void {
    for (session.transcript.entries.items) |entry| {
        switch (entry) {
            .system_note => |body| {
                if (std.mem.eql(u8, body, note)) return;
            },
            else => {},
        }
    }

    try session.transcript.append(allocator, .{ .system_note = note });
    if (!persist) return;
    const index = session.transcript.len() - 1;
    try session.appendPersistedEntry(
        allocator,
        session.transcript.entryIdAt(index),
        session.transcript.at(index),
    );
    session.last_persisted_len = session.transcript.len();
}

pub fn readSessionMeta(allocator: std.mem.Allocator, session_id: []const u8) !session_events.Meta {
    const source_dir = try session_paths.sessionDir(allocator, session_id);
    defer allocator.free(source_dir);
    const source_meta_path = try std.fs.path.join(allocator, &.{ source_dir, "meta.json" });
    defer allocator.free(source_meta_path);
    return try session_events.readMeta(allocator, source_meta_path);
}

fn sessionEventsExist(allocator: std.mem.Allocator, session_id: []const u8) !bool {
    const source_dir = try session_paths.sessionDir(allocator, session_id);
    defer allocator.free(source_dir);
    const events_path = try std.fs.path.join(allocator, &.{ source_dir, "events.jsonl" });
    defer allocator.free(events_path);
    return zts.file_io.fileExists(allocator, events_path);
}

fn restoreStoredApprovalPolicy(
    session: *AgentSession,
    meta: *const session_events.Meta,
) void {
    // Restore the stored approval policy (if any) so --resume inherits it.
    // The policy tag string is parsed back to the enum; unknown tags are
    // silently ignored so old sessions without the field do not break.
    if (meta.approval_policy) |tag| {
        if (std.mem.eql(u8, tag, "auto_approve")) {
            session.stored_approval_policy = .auto_approve;
        } else if (std.mem.eql(u8, tag, "auto_reject")) {
            session.stored_approval_policy = .auto_reject;
        } else if (std.mem.eql(u8, tag, "ask")) {
            session.stored_approval_policy = .ask;
        }
    }
}

pub fn restampSessionIdentity(
    allocator: std.mem.Allocator,
    session: *const AgentSession,
    provider: Provider,
    model: []const u8,
) !void {
    const meta_path = session.meta_path orelse return;
    var meta = try session_events.readMeta(allocator, meta_path);
    defer session_events.freeMeta(allocator, &meta);
    try session_events.writeMeta(allocator, meta_path, .{
        .session_id = meta.session_id,
        .workspace_realpath = meta.workspace_realpath,
        .created_at_unix_ms = meta.created_at_unix_ms,
        .parent_id = meta.parent_id,
        .policy_hash = meta.policy_hash,
        .protocol_hash = meta.protocol_hash,
        .approval_policy = meta.approval_policy,
        .provider = provider.publicName(),
        .model = model,
    });
}

fn buildLocalToolsJson(allocator: std.mem.Allocator, registry: *const Registry) ![]u8 {
    var buf = TextBuffer.init(allocator);
    defer buf.deinit();
    try local_client.writeToolsArray(buf.writer(), registry);
    return try buf.toOwnedSlice();
}

fn buildDeepSeekToolsJson(allocator: std.mem.Allocator, registry: *const Registry) ![]u8 {
    var buf = TextBuffer.init(allocator);
    defer buf.deinit();
    try deepseek_client.writeToolsArray(buf.writer(), registry);
    return try buf.toOwnedSlice();
}
