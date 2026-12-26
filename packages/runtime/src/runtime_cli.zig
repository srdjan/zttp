const std = @import("std");
const writeAllFd = @import("posix_util.zig").writeAllFd;
const builtin = @import("builtin");

const Server = @import("server.zig").Server;
const ServerConfig = @import("server.zig").ServerConfig;
const engine = @import("engine_adapter.zig");
const contract_runtime = @import("contract_runtime.zig");
const replay_runner = @import("replay_runner.zig");
const test_runner = @import("test_runner.zig");
const feature_options = @import("runtime_feature_options");
const project_config_mod = @import("project_config");
const retired_authority = project_config_mod.retired_authority;
const self_extract = @import("self_extract.zig");
const live_reload_mod = @import("runtime_features.zig").live_reload;
const serve_policy = @import("serve_policy.zig");
const shared = @import("cli_shared.zig");
const runtime_config_mod = @import("runtime_config.zig");

const embedded_handler = @import("embedded_handler");

pub fn main(init: std.process.Init.Minimal) !void {
    var debug_alloc: if (builtin.mode == .debug) std.heap.SafeAllocator else void =
        if (builtin.mode == .debug) .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 }) else {};
    defer if (builtin.mode == .debug) {
        _ = debug_alloc.deinit();
    };
    const allocator = if (builtin.mode == .debug) debug_alloc.allocator() else std.heap.smp_allocator;

    // Check for self-extracting binary payload before anything else. A payload
    // this runtime cannot read is not the same as no payload: swallowing it
    // would start the plain CLI on a binary somebody deployed as a service,
    // and that CLI serves whatever project is in the working directory. So
    // every error here stops the binary; only `null` means a plain runtime.
    const self_payload = self_extract.detect(allocator) catch |err| {
        var buf: [256]u8 = undefined;
        shared.writeStderrLine(artifactDetectFailureMessage(err, &buf));
        std.process.exit(1);
    };

    const args = try shared.collectArgs(allocator, init.args);
    defer {
        for (args) |arg| allocator.free(arg);
        allocator.free(args);
    }

    const user_args = args[1..];
    const command = if (user_args.len == 0) "" else user_args[0];

    if (self_payload) |payload| {
        defer payload.deinit(allocator);
        switch (classifyAppendedInvocation(user_args)) {
            .serve => {
                serveAppended(allocator, &payload, user_args) catch |err| {
                    if (err == error.HelpRequested) return;
                    if (err == error.UnknownArgument or err == error.UnknownOption) std.process.exit(1);
                    return err;
                };
                return;
            },
            .attest => {
                try attestPayload(allocator, &payload);
                return;
            },
            .version => {
                try shared.printVersion();
                return;
            },
            .help => {
                try printAppendedHelp();
                return;
            },
            .unknown_positional => |arg| {
                std.debug.print("Unknown argument for self-contained binary: {s}\n\n", .{arg});
                try printAppendedHelp();
                std.process.exit(1);
            },
        }
        return;
    }

    if (user_args.len == 0) {
        if (embedded_handler.bytecode.len > 0) {
            try serveRefusingSource(allocator, &.{}, init.environ);
            return;
        }
        try printHelp();
        return;
    }

    if (std.mem.eql(u8, command, "serve")) {
        try serveRefusingSource(allocator, user_args[1..], init.environ);
        return;
    }
    if (std.mem.eql(u8, command, "attest")) {
        try attestCommand(allocator);
        return;
    }
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) {
        try shared.printVersion();
        return;
    }
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "help")) {
        try printHelp();
        return;
    }

    // Bare options apply to the embedded handler.
    try serveRefusingSource(allocator, user_args, init.environ);
}

fn artifactDetectFailureMessage(err: anyerror, buf: []u8) []const u8 {
    return switch (err) {
        error.UnsupportedArtifactFormat => "This binary carries a handler payload in a format this runtime cannot read. Rebuild the artifact with the current toolchain.",
        error.PayloadTooLarge => "This binary carries a handler payload larger than the 100 MiB this runtime reads. Refusing to start.",
        error.CorruptArtifact => "This binary carries a handler payload that is damaged. Refusing to start; rebuild or redeploy the artifact.",
        error.UnreadableSelf => "Could not read this binary to inspect it for a handler payload. Ensure the binary has read permissions. Refusing to start.",
        else => std.fmt.bufPrint(buf, "Could not inspect this binary for a handler payload: {s}. Refusing to start.", .{@errorName(err)}) catch
            "Could not inspect this binary for a handler payload. Refusing to start.",
    };
}

/// Serve, and exit 1 when the source was refused. The refusal text is already printed,
/// so a returned error would add an error trace.
fn serveRefusingSource(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    environ: std.process.Environ,
) !void {
    serveCommandWithEnviron(allocator, argv, environ) catch |err| {
        if (err == error.SourceRefused) std.process.exit(1);
        return err;
    };
}

fn attestCommand(allocator: std.mem.Allocator) !void {
    var payload = (try self_extract.detect(allocator)) orelse {
        try shared.writeStdoutLine("{\"error\":\"no embedded payload; attest is only available on self-extracting binaries\"}");
        std.process.exit(1);
    };
    defer payload.deinit(allocator);

    try attestPayload(allocator, &payload);
}

fn attestPayload(allocator: std.mem.Allocator, payload: *const self_extract.Payload) !void {
    const contract_json = payload.contract_json orelse {
        try shared.writeStdoutLine("{\"error\":\"embedded payload has no contract\"}");
        std.process.exit(1);
    };

    var raw = contract_runtime.parseContractJson(allocator, contract_json) catch |err| {
        if (err == error.UnsupportedRuntimeAuthority) return err;
        try shared.writeStdoutLine("{\"error\":\"failed to parse contract\"}");
        std.process.exit(1);
    };
    defer raw.deinit();
    const contract = raw.rawView();

    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(payload.bytecode, &actual, .{});

    const policy_hex = std.fmt.bytesToHex(contract.policy_hash, .lower);
    const artifact_hex = std.fmt.bytesToHex(contract.artifact_sha256, .lower);
    const actual_hex = std.fmt.bytesToHex(actual, .lower);
    const cap_hex = if (contract.capabilities) |caps|
        std.fmt.bytesToHex(caps.hash, .lower)
    else
        @as([64]u8, @splat('0'));

    var buf: [1024]u8 = undefined;
    const line = try std.fmt.bufPrint(
        &buf,
        "{{\"policyHash\":\"{s}\",\"artifactSha256\":\"{s}\",\"artifactActual\":\"{s}\",\"capabilityHash\":\"{s}\"}}\n",
        .{ &policy_hex, &artifact_hex, &actual_hex, &cap_hex },
    );
    try writeAllFd(std.c.STDOUT_FILENO, line);
}

const AppendedInvocation = union(enum) {
    serve,
    attest,
    version,
    help,
    unknown_positional: []const u8,
};

fn classifyAppendedInvocation(argv: []const []const u8) AppendedInvocation {
    if (argv.len == 0) return .serve;
    const command = argv[0];
    if (std.mem.eql(u8, command, "attest")) return appendedCommandNoArgs(argv, .attest);
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) return appendedCommandNoArgs(argv, .version);
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help")) return appendedCommandNoArgs(argv, .help);
    if (!std.mem.startsWith(u8, command, "-")) return .{ .unknown_positional = command };
    return .serve;
}

fn appendedCommandNoArgs(argv: []const []const u8, tag: std.meta.Tag(AppendedInvocation)) AppendedInvocation {
    if (argv.len > 1) return .{ .unknown_positional = argv[1] };
    return switch (tag) {
        .attest => .attest,
        .version => .version,
        .help => .help,
        .serve,
        .unknown_positional,
        => unreachable,
    };
}

pub fn serveCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    return serveCommandWithEnviron(allocator, argv, .empty);
}

/// Parse `--_debug-panic-path`. ReleaseFast and ReleaseSmall builds refuse the
/// flag because the panic hook is not compiled in. The mode is a parameter so
/// a Debug test binary can exercise the refusal.
fn parseDebugPanicPathFlag(
    comptime mode: std.lang.Optimize,
    config: *ServerConfig,
    i: *usize,
    argv: []const []const u8,
) !void {
    if (comptime !runtime_config_mod.debugHooksEnabledIn(mode)) return error.DebugPanicPathNeedsDebugOrSafeBuild;
    config.runtime_config.debug_panic_path = try shared.takeArg(i, argv, error.MissingDebugPanicPath);
}

fn applyDebugPanicPathDefault(config: *ServerConfig, debug_panic_path: ?[]const u8) void {
    if (debug_panic_path) |path| {
        if (config.runtime_config.debug_panic_path == null) {
            config.runtime_config.debug_panic_path = path;
        }
    }
}

pub fn serveCommandWithEnviron(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    environ: std.process.Environ,
) !void {
    return serveWithReport(allocator, argv, environ, .proof_card);
}

/// `serve --test`, as `zttp test` runs it: the one check of the command prints
/// the "Pre-test check failed" report when it refuses.
pub fn testServeCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    return serveWithReport(allocator, argv, .empty, .pre_test);
}

fn serveWithReport(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    environ: std.process.Environ,
    report: serve_policy.Report,
) !void {
    const debug_panic_path: ?[]const u8 = if (runtime_config_mod.debug_hooks_enabled)
        environ.getPosix("ZTTP_DEBUG_PANIC_PATH")
    else
        null;

    // The internal runtime has no live reload. Refuse every `--watch` token
    // before parsing, so a flag value that spells it keeps the same refusal.
    if (!feature_options.enable_live_reload) {
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "--watch")) {
                std.log.err("--watch is not available in zttp-runtime; use the zttp developer CLI", .{});
                std.process.exit(1);
            }
        }
    }

    var request = parseServeArgs(allocator, argv) catch |err| {
        if (err == error.HelpRequested) return;
        return err;
    };
    defer request.deinit(allocator);
    const feature_flags = request.flags;
    var config = request.config;
    applyDebugPanicPathDefault(&config, debug_panic_path);
    warnDangerousServeFlags(feature_flags.force_swap, config.skip_env_check);

    // The check of `zttp check` runs before replay, fixture execution,
    // watching, or pool initialization can run the source.
    var checked = try serve_policy.checkServeSource(allocator, request.serveSource(), request.project_start, request.sqlite_override, report);
    defer checked.deinit(allocator);
    // A source file runs as the bytes that the check read, never as the path.
    if (checked.source) |*source| config.handler = .{ .checked_file = source };
    applyCheckedServePolicy(&config, &checked);
    applyCheckedImports(&config, &checked);
    if (feature_options.enable_live_reload) config.runtime_config.report_nonblocking_source_diagnostics = false;

    if (config.runtime_config.replay_file_path != null) {
        replay_runner.run(allocator, config.executionSpec()) catch |err| {
            if (err != error.ReplayVerificationFailed) {
                std.log.err("Replay error: {}", .{err});
            }
            std.process.exit(replayExitCode(err));
        };
        return;
    }

    if (config.runtime_config.test_file_path != null) {
        test_runner.run(allocator, config.executionSpec()) catch |err| {
            if (err != error.TestsFailed and err != error.InvalidTestFixture) {
                std.log.err("Test error: {}", .{err});
            }
            std.process.exit(if (err == error.TestsFailed) 1 else 2);
        };
        return;
    }

    var server = Server.init(allocator, config) catch |err| {
        std.log.err("Failed to initialize server: {}", .{err});
        std.process.exit(1);
    };
    defer server.deinit();

    // Start with proven live reload if --watch was requested
    if (feature_flags.watch_enabled) {
        const handler_path = switch (config.handler) {
            .checked_file => |source| source.path,
            else => {
                std.log.err("--watch requires a file-based handler (not --eval or embedded)", .{});
                std.process.exit(1);
            },
        };

        var watch_set = shared.buildWatchSet(allocator, argv) catch |err| {
            std.log.err("Failed to build watch set: {}", .{err});
            std.process.exit(1);
        };
        defer watch_set.deinit(allocator);

        var live_reload = live_reload_mod.LiveReloadState.init(
            allocator,
            &server,
            handler_path,
            watch_set.paths,
            watch_set.source_dirs,
            .{
                .prove = feature_flags.prove_enabled,
                .force_swap = feature_flags.force_swap,
                .project_start = request.project_start,
                .sql_schema_path = config.runtime_config.sqlite_path,
            },
            live_reload_mod.InitialCheck.take(&checked),
        );
        defer live_reload.deinit();

        server.runWithBackgroundWork(&live_reload, watcherThread) catch |err| {
            reportServerError(err, config.port);
            std.process.exit(1);
        };
    } else {
        server.run() catch |err| {
            reportServerError(err, config.port);
            std.process.exit(1);
        };
    }
}

/// A source handler builds each runtime from the import bytes that the check
/// read. Embedded bytecode has no source graph to build.
fn applyCheckedImports(config: *ServerConfig, checked: *const serve_policy.CheckedServe) void {
    switch (config.handler) {
        .checked_file, .inline_code, .prepared_eval => config.runtime_config.imports = &checked.imports,
        .embedded_bytecode, .appended_payload => {},
    }
}

fn applyCheckedServePolicy(config: *ServerConfig, checked: *const serve_policy.CheckedServe) void {
    const policy = if (checked.policy) |*configured| configured else return;
    const contract = if (checked.contract) |*analyzed| analyzed else return;
    config.runtime_config.dev_capability_policy = engine.contractRuntimePolicy(contract, policy);
    config.runtime_config.runtime_policy_index_required =
        engine.contractRequiresRuntimePolicyIndex(contract);
}

fn replayExitCode(err: anyerror) u8 {
    return if (err == error.ReplayVerificationFailed) 1 else 2;
}

/// Print a server-run failure. A port already in use is the most common
/// first-run failure, so it gets an actionable line naming the port and the
/// remedy instead of the bare `error.AddressInUse`, which prints after the
/// green proof card and reads like success followed by a cryptic crash.
fn reportServerError(err: anyerror, port: u16) void {
    if (err == error.AddressInUse) {
        if (!builtin.is_test) {
            var buf: [160]u8 = undefined;
            const line = formatAddressInUse(&buf, port) catch return;
            _ = std.c.write(std.c.STDERR_FILENO, line.ptr, line.len);
        }
        return;
    }
    std.log.err("Server error: {}", .{err});
}

/// Emit one warning line per active safety-disabling flag. These flags are
/// opt-in and legitimate, but a user (often in a script) should get a visible
/// signal rather than silently bypassing a guard. Gated out of tests to match
/// `reportServerError`; the spawning path is exercised by the CLI E2E smokes.
fn warnDangerousServeFlags(force_swap: bool, skip_env_check: bool) void {
    if (builtin.is_test) return;
    if (force_swap) std.log.warn(
        "--force-swap: breaking contract changes will be applied on reload without confirmation",
        .{},
    );
    if (skip_env_check) std.log.warn(
        "--no-env-check: startup environment validation is disabled",
        .{},
    );
}

/// Render the actionable port-in-use line into `buf`. Split out from
/// `reportServerError` so the message (port number + remedy) is unit-testable
/// without binding a socket.
fn formatAddressInUse(buf: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "Port {d} is already in use. Pass a different port with -p <PORT>.\n",
        .{port},
    );
}

/// The `serve` flags that only the developer start reads.
const ServeFeatureFlags = struct {
    /// The source file that the command runs, from the command line or the
    /// project entry. Null for `-e` and embedded handlers. The serve check reads
    /// it once and returns the bytes that the runtime runs.
    entry_path: ?[]const u8 = null,
    watch_enabled: bool = false,
    prove_enabled: bool = false,
    force_swap: bool = false,
};

/// One parsed `serve` command line. The project, resolved paths, and prepared
/// eval code live through server and watcher shutdown.
const ServeRequest = struct {
    config: ServerConfig,
    flags: ServeFeatureFlags,
    project: ?project_config_mod.ProjectConfig,
    project_entry: ?[]u8,
    project_sqlite: ?[]u8,
    project_start: ?[]const u8,
    sqlite_override: ?[]const u8,

    /// What the serve check reads: the entry file, or the handler as parsed.
    fn serveSource(self: *const ServeRequest) serve_policy.ServeSource {
        if (self.flags.entry_path) |path| return .{ .entry_file = path };
        return .{ .handler = self.config.handler };
    }

    pub fn deinit(self: *ServeRequest, allocator: std.mem.Allocator) void {
        freePreparedEval(allocator, &self.config);
        if (self.project_entry) |path| allocator.free(path);
        if (self.project_sqlite) |path| allocator.free(path);
        if (self.project) |*project| project.deinit(allocator);
        self.* = undefined;
    }
};

fn freePreparedEval(allocator: std.mem.Allocator, config: *ServerConfig) void {
    switch (config.handler) {
        .prepared_eval => |prepared| {
            allocator.free(prepared.code);
            config.handler = .{ .inline_code = "" };
        },
        else => {},
    }
}

/// Parse a single flag shared between `serve` and `serve --appended`.
/// Returns true if `arg` (at index `i.*`) was recognized. Advances `i.*`
/// past consumed value tokens. Returns false if the flag is not one of the
/// shared set, leaving `i.*` unchanged so the caller can handle it.
fn parseCommonServeFlag(
    arg: []const u8,
    i: *usize,
    argv: []const []const u8,
    config: *ServerConfig,
) !bool {
    if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) {
        const value = try shared.takeArg(i, argv, error.MissingPortValue);
        config.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidPort;
        return true;
    }
    if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--host")) {
        config.host = try shared.takeArg(i, argv, error.MissingHostValue);
        return true;
    }
    if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet")) {
        config.log_requests = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--outbound-http")) {
        config.runtime_config.outbound_http_enabled = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--outbound-host")) {
        config.runtime_config.outbound_http_enabled = true;
        config.runtime_config.outbound_allow_host = try shared.takeArg(i, argv, error.MissingOutboundHost);
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-env-check")) {
        config.skip_env_check = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--security-log")) {
        config.security_log_path = try shared.takeArg(i, argv, error.MissingSecurityLogPath);
        return true;
    }
    if (std.mem.eql(u8, arg, "--incident-log")) {
        config.runtime_config.incident_log_path = try shared.takeArg(i, argv, error.MissingIncidentLog);
        return true;
    }
    if (std.mem.eql(u8, arg, "--lifecycle")) {
        const value = try shared.takeArg(i, argv, error.MissingLifecycleValue);
        config.lifecycle_override = parseLifecycle(value) orelse return error.InvalidLifecycleValue;
        return true;
    }
    return false;
}

fn parseServeArgs(allocator: std.mem.Allocator, argv: []const []const u8) !ServeRequest {
    var io_backend = shared.threadedIo(allocator);
    defer io_backend.deinit();
    const io = io_backend.io();

    const explicit_path = shared.findPositionalPath(argv);
    var project = try project_config_mod.discover(allocator, io, explicit_path);
    // ServerConfig borrows strings (host, entry, static_dir, ...) from
    // `project` and owns any `.prepared_eval.code` allocated by `-e` / `--eval`.
    // Both stay owned by the returned `ServeRequest` and are freed by
    // `ServeRequest.deinit` after `Server.deinit()`, or here via `errdefer`.
    errdefer if (project) |*p| p.deinit(allocator);

    const has_embedded = embedded_handler.bytecode.len > 0;

    var config = ServerConfig{
        .handler = if (has_embedded)
            .{ .embedded_bytecode = &embedded_handler.bytecode }
        else
            .{ .inline_code = "" },
        .runtime_config = .{},
    };
    errdefer freePreparedEval(allocator, &config);

    if (project) |*cfg| {
        config.port = cfg.port;
        config.host = cfg.host;
        config.static_dir = cfg.static_dir;
        config.runtime_config.outbound_http_enabled = cfg.outbound_http;
        if (cfg.outbound_hosts.len > 1) return error.UnsupportedMultipleOutboundHosts;
        if (cfg.outbound_hosts.len == 1) {
            config.runtime_config.outbound_allow_host = cfg.outbound_hosts[0];
        }
    }

    var flags = ServeFeatureFlags{
        .entry_path = if (has_embedded) null else if (project) |*cfg| cfg.entry else null,
    };
    var handler_set = has_embedded or project != null;
    try applyServeFlags(allocator, argv, &config, &handler_set, &flags, null);

    if (!handler_set) {
        std.log.err("No handler specified. Use `zttp init`, `zttp serve <file>`, or build with -Dhandler=<path>.", .{});
        return error.NoHandler;
    }

    const sqlite_override = config.runtime_config.sqlite_path;
    var project_entry: ?[]u8 = null;
    errdefer if (project_entry) |path| allocator.free(path);
    var project_sqlite: ?[]u8 = null;
    errdefer if (project_sqlite) |path| allocator.free(path);
    if (project) |*cfg| {
        if (explicit_path == null and flags.entry_path != null) {
            const entry = try cfg.resolvedEntry(allocator);
            project_entry = entry;
            flags.entry_path = entry;
        }
        if (sqlite_override == null) {
            project_sqlite = try cfg.resolvedSqlitePath(allocator);
            config.runtime_config.sqlite_path = project_sqlite;
        }
    }

    return .{
        .config = config,
        .flags = flags,
        .project = project,
        .project_entry = project_entry,
        .project_sqlite = project_sqlite,
        .project_start = if (flags.entry_path != null) explicit_path else null,
        .sqlite_override = sqlite_override,
    };
}

/// The `serve` flag grammar, applied to `config`. Split out of `parseServeArgs`
/// so `validateServeFlags` checks the exact same rules without discovering a
/// project. `handler_set` becomes true when a flag or path names a handler.
fn applyServeFlags(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    config: *ServerConfig,
    handler_set: *bool,
    flags: *ServeFeatureFlags,
    rejected: ?*?[]const u8,
) !void {
    errdefer freePreparedEval(allocator, config);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (try parseCommonServeFlag(arg, &i, argv, config)) continue;
        if (std.mem.eql(u8, arg, "--help")) {
            try printServeHelp();
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--eval")) {
            const raw_eval = try shared.takeArg(&i, argv, error.MissingEvalCode);
            const prepared = try shared.prepareInlineSource(allocator, raw_eval);
            freePreparedEval(allocator, config);
            config.handler = prepared;
            flags.entry_path = null;
            handler_set.* = true;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--memory")) {
            const value = try shared.takeArg(&i, argv, error.MissingMemoryValue);
            config.runtime_config.memory_limit = shared.parseSize(value) catch return error.InvalidMemorySize;
        } else if (std.mem.eql(u8, arg, "--max-body-size")) {
            const value = try shared.takeArg(&i, argv, error.MissingMaxBodySize);
            config.max_body_size = shared.parseSize(value) catch return error.InvalidMaxBodySize;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--pool")) {
            const value = try shared.takeArg(&i, argv, error.MissingPoolValue);
            config.pool_size = std.fmt.parseInt(usize, value, 10) catch return error.InvalidPoolSize;
        } else if (std.mem.eql(u8, arg, "--static")) {
            config.static_dir = try shared.takeArg(&i, argv, error.MissingStaticDir);
        } else if (std.mem.eql(u8, arg, "--outbound-timeout-ms")) {
            const value = try shared.takeArg(&i, argv, error.MissingOutboundTimeout);
            config.runtime_config.outbound_http_enabled = true;
            config.runtime_config.outbound_timeout_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOutboundTimeout;
            if (config.runtime_config.outbound_timeout_ms == 0) return error.InvalidOutboundTimeout;
        } else if (std.mem.eql(u8, arg, "--outbound-max-response")) {
            const value = try shared.takeArg(&i, argv, error.MissingOutboundMaxResponse);
            config.runtime_config.outbound_http_enabled = true;
            config.runtime_config.outbound_max_response_bytes = shared.parseSize(value) catch return error.InvalidOutboundMaxResponse;
        } else if (std.mem.eql(u8, arg, "--sqlite")) {
            config.runtime_config.sqlite_path = try shared.takeArg(&i, argv, error.MissingSqlitePath);
        } else if (std.mem.eql(u8, arg, "--trace")) {
            config.runtime_config.trace_file_path = try shared.takeArg(&i, argv, error.MissingTraceFile);
        } else if (std.mem.eql(u8, arg, "--_debug-panic-path")) {
            try parseDebugPanicPathFlag(builtin.mode, config, &i, argv);
        } else if (std.mem.eql(u8, arg, "--replay")) {
            config.runtime_config.replay_file_path = try shared.takeArg(&i, argv, error.MissingReplayFile);
        } else if (std.mem.eql(u8, arg, "--test")) {
            config.runtime_config.test_file_path = try shared.takeArg(&i, argv, error.MissingTestFile);
        } else if (std.mem.eql(u8, arg, "--watch")) {
            flags.watch_enabled = true;
        } else if (std.mem.eql(u8, arg, "--prove")) {
            flags.prove_enabled = true;
        } else if (std.mem.eql(u8, arg, "--force-swap")) {
            flags.force_swap = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            freePreparedEval(allocator, config);
            flags.entry_path = arg;
            handler_set.* = true;
        } else {
            if (rejected) |slot| slot.* = arg;
            return error.UnknownOption;
        }
    }
}

/// Check the `serve` flags that `zttp dev` forwards to its serve child, using
/// the same grammar as `serve`, before any analysis runs. It reads no project
/// and starts no server. It returns the first flag error `serve` would return.
pub fn validateServeFlags(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    var handler_set = false;
    var flags = ServeFeatureFlags{};
    try applyServeFlags(arena.allocator(), argv, &config, &handler_set, &flags, null);
}

/// The flag `serve` refuses as unknown in `argv`, or null. It runs the same
/// grammar as `validateServeFlags`, so the flag list lives in one place. A
/// `--help` before the flag would have stopped the original parse, so the
/// rerun prints nothing that the original run did not.
pub fn unknownServeFlag(argv: []const []const u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    var handler_set = false;
    var flags = ServeFeatureFlags{};
    var rejected: ?[]const u8 = null;
    applyServeFlags(arena.allocator(), argv, &config, &handler_set, &flags, &rejected) catch {};
    return rejected;
}

/// Plain-language text for a `serve` flag-parse error. Unlisted errors keep the
/// Zig error name, so no failure is hidden.
pub fn serveFlagErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidPort => "the port must be a whole number from 0 to 65535 (-p, --port)",
        error.MissingPortValue => "-p and --port need a port number",
        error.MissingHostValue => "-h and --host need a host name",
        error.UnknownOption, error.UnknownArgument => "unknown option",
        else => @errorName(err),
    };
}

/// The one-line failure for a bad serve flag, as `command` ("serve" or "dev")
/// reports it. An unknown option is named when `argv` contains it. The text
/// lives in `buf`. If `buf` is too small, this returns the bare message.
pub fn formatFlagFailure(buf: []u8, command: []const u8, err: anyerror, argv: []const []const u8) []const u8 {
    const message = serveFlagErrorMessage(err);
    if (err == error.UnknownOption) {
        if (unknownServeFlag(argv)) |flag| {
            return std.fmt.bufPrint(
                buf,
                "zttp {s}: unknown option '{s}'. Run `zttp {s} --help` for usage.",
                .{ command, flag, command },
            ) catch message;
        }
    }
    return std.fmt.bufPrint(
        buf,
        "zttp {s}: {s}. Run `zttp {s} --help` for usage.",
        .{ command, message, command },
    ) catch message;
}

test "formatFlagFailure names the command in both places" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "zttp dev: the port must be a whole number from 0 to 65535 (-p, --port). Run `zttp dev --help` for usage.",
        formatFlagFailure(&buf, "dev", error.InvalidPort, &.{}),
    );
    try std.testing.expectEqualStrings(
        "zttp serve: -h and --host need a host name. Run `zttp serve --help` for usage.",
        formatFlagFailure(&buf, "serve", error.MissingHostValue, &.{}),
    );
    try std.testing.expectEqualStrings(
        "zttp dev: OutOfMemory. Run `zttp dev --help` for usage.",
        formatFlagFailure(&buf, "dev", error.OutOfMemory, &.{}),
    );
    try std.testing.expectEqualStrings(
        "zttp serve: unknown option '--bogus'. Run `zttp serve --help` for usage.",
        formatFlagFailure(&buf, "serve", error.UnknownOption, &.{ "-p", "3000", "handler.ts", "--bogus" }),
    );
    // A flag value that looks like an option is not the rejected flag.
    try std.testing.expectEqualStrings(
        "zttp dev: unknown option '-x'. Run `zttp dev --help` for usage.",
        formatFlagFailure(&buf, "dev", error.UnknownOption, &.{ "-h", "-weird-host", "-x" }),
    );
    try std.testing.expectEqualStrings(
        "zttp dev: unknown option. Run `zttp dev --help` for usage.",
        formatFlagFailure(&buf, "dev", error.UnknownOption, &.{}),
    );
}

test "validateServeFlags applies the serve grammar without a project" {
    const a = std.testing.allocator;
    try validateServeFlags(a, &.{ "-p", "3000", "handler.ts", "--watch", "--prove" });
    try validateServeFlags(a, &.{});
    try std.testing.expectError(error.InvalidPort, validateServeFlags(a, &.{ "-p", "abc", "handler.ts" }));
    try std.testing.expectError(error.InvalidPort, validateServeFlags(a, &.{ "--port", "99999" }));
    try std.testing.expectError(error.MissingPortValue, validateServeFlags(a, &.{"--port"}));
    try std.testing.expectError(error.MissingHostValue, validateServeFlags(a, &.{"-h"}));
    try std.testing.expectError(error.UnknownOption, validateServeFlags(a, &.{"--bogus"}));
}

fn watcherThread(live_reload: *live_reload_mod.LiveReloadState) void {
    var io_backend = shared.threadedIo(live_reload.allocator);
    defer io_backend.deinit();

    live_reload.run(io_backend.io()) catch |err| {
        std.log.err("Live reload error: {}", .{err});
    };
}

fn parseLifecycle(str: []const u8) ?contract_runtime.PoolingPolicy {
    if (std.mem.eql(u8, str, "ephemeral")) return .ephemeral;
    if (std.mem.eql(u8, str, "bounded")) return .reuse_bounded_by_count;
    if (std.mem.eql(u8, str, "ttl")) return .reuse_bounded_by_ttl;
    if (std.mem.eql(u8, str, "reuse")) return .reuse_unbounded;
    return null;
}

/// Build the base ServerConfig for a self-contained (deployed) binary from its
/// appended payload. The embedded section-4 capability policy is wired as the
/// enforcement source (`dev_capability_policy`) so the deployed binary restricts
/// egress/env/cache/sql to the proven allowlist, matching dev/serve. Without
/// this wiring a deployed handler fell back to the
/// allow-all stub policy and ran effectively unsandboxed.
fn appendedServerConfig(payload: *const self_extract.Payload) ServerConfig {
    // The port is `project_config.default_port`, which the curl hint of
    // `zttp deploy` prints; -p PORT still overrides.
    return .{
        .handler = .{ .appended_payload = .{
            .bytecode = payload.bytecode,
            .dep_bytecodes = payload.dep_bytecodes,
        } },
        .contract_json = payload.contract_json,
        .attestation_jws = payload.attestation_jws,
        .policy_section_sha256 = payload.policy_section_sha256,
        .policy_section = payload.policy_section,
        .certificate = payload.certificate,
        // The deployed binary runs the interpreter against the appended bytecode,
        // so (like dev/serve) it needs the contract-derived allowlist supplied as
        // `dev_capability_policy`; otherwise applyEmbeddedCapabilityPolicy keeps
        // the allow-all stub and egress/env/cache/sql go unenforced.
        .runtime_config = .{
            .dev_capability_policy = payload.policy,
            .outbound_http_enabled = payload.policy.egress.enabled and payload.policy.egress.values.len > 0,
        },
    };
}

fn serveAppended(allocator: std.mem.Allocator, payload: *const self_extract.Payload, argv: []const []const u8) !void {
    var config = appendedServerConfig(payload);

    try parseAppendedServeArgs(argv, &config, true);

    var server = Server.init(allocator, config) catch |err| {
        std.log.err("Failed to initialize server: {}", .{err});
        std.process.exit(1);
    };
    defer server.deinit();

    server.run() catch |err| {
        // Same chokepoint as serveCommand: a deployed binary is the path most
        // likely to hit AddressInUse on a fresh host, so surface the actionable
        // port message and exit non-zero rather than logging a bare error and
        // returning 0 (which supervisors read as a clean start).
        reportServerError(err, config.port);
        std.process.exit(1);
    };
}

fn parseAppendedServeArgs(argv: []const []const u8, config: *ServerConfig, emit_diagnostics: bool) !void {
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (try parseCommonServeFlag(arg, &i, argv, config)) continue;
        if (std.mem.eql(u8, arg, "--help")) {
            if (emit_diagnostics) try printAppendedHelp();
            return error.HelpRequested;
        }
        if (!std.mem.startsWith(u8, arg, "-")) {
            if (emit_diagnostics) {
                std.debug.print("Unknown argument for self-contained binary: {s}\n\n", .{arg});
                try printAppendedHelp();
            }
            return error.UnknownArgument;
        }
        if (emit_diagnostics) {
            std.debug.print("Unknown option for self-contained binary: {s}\n\n", .{arg});
            try printAppendedHelp();
        }
        return error.UnknownOption;
    }
}

const common_serve_options =
    \\  -p, --port <PORT>     Port to listen on
    \\  -h, --host <HOST>     Host to bind to
    \\  -q, --quiet           Disable request logging
    \\  --no-env-check        Skip required environment checks
    \\  --security-log <FILE> Write security decisions to FILE
    \\  --incident-log <FILE> Append runtime soundness incidents as JSONL
    \\  --outbound-http       Enable native outbound HTTP bridge
    \\  --outbound-host <H>   Restrict outbound bridge to exact host H (host only, not port)
    \\  --lifecycle <MODE>    ephemeral, bounded, ttl, or reuse
    \\
;

fn printAppendedHelp() !void {
    const heading =
        \\Usage: <binary> [options]
        \\       <binary> attest
        \\       <binary> version
        \\       <binary> help
        \\
        \\Options:
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, heading ++ common_serve_options);
}

/// Every verb `main` dispatches, for the drift gate below. `serve` is also the
/// bare-argument default, and `--version` / `--help` are spellings of two of
/// these, so the list is the set of names a user can type as a subcommand.
const dispatched_verbs = [_][]const u8{
    "serve", "attest", "version", "help",
};

fn printHelp() !void {
    try writeAllFd(std.c.STDOUT_FILENO, runtime_help_text);
}

const runtime_help_text =
    \\zttp-runtime - serverless runtime
    \\
    \\Usage:
    \\  zttp-runtime serve [options]                Serve the embedded handler
    \\  zttp-runtime attest                          Requires a self-contained binary
    \\  zttp-runtime version                         Show version
    \\  zttp-runtime help                            Show this help
    \\
    \\For compile and prove commands, use `zts`.
    \\For init, dev, deploy, and expert commands, use `zttp`.
    \\
;

fn printServeHelp() !void {
    if (!feature_options.enable_live_reload) {
        const heading =
            \\zttp-runtime serve [options]
            \\Serve the handler embedded in this runtime.
            \\
            \\Options:
            \\
        ;
        const embedded_options =
            \\  -m, --memory <SIZE>   JS runtime memory limit
            \\  --max-body-size <SIZE> Request body limit (default 1m); oversize returns 413
            \\  -n, --pool <N>        Runtime pool size
            \\  --static <DIR>        Serve static files from directory
            \\  --outbound-timeout-ms Outbound fetch deadline in ms, greater than 0
            \\  --outbound-max-response <SIZE>
            \\  --sqlite <FILE>       SQLite database path for zttp:sql
            \\  --trace <FILE>        Record handler I/O traces to JSONL file
            \\
        ;
        return writeAllFd(std.c.STDOUT_FILENO, heading ++ common_serve_options ++ embedded_options);
    }
    const help =
        \\zttp serve [options] <handler.ts>
        \\zttp serve -e "function handler(req: Request): Response { return Response.json({ok:true}); }"
        \\
        \\Options:
        \\  -p, --port <PORT>     Port to listen on
        \\  -h, --host <HOST>     Host to bind to
        \\  -e, --eval <CODE>     Evaluate virtual inline handler source
        \\  -m, --memory <SIZE>   JS runtime memory limit
        \\  --max-body-size <SIZE> Request body limit (default 1m); oversize returns 413
        \\  -n, --pool <N>        Runtime pool size
        \\  -q, --quiet           Disable request logging
        \\  --static <DIR>        Serve static files from directory
        \\  --outbound-http       Enable native outbound HTTP bridge
        \\  --outbound-host <H>   Restrict outbound bridge to exact host H (host only, not port)
        \\  --outbound-timeout-ms Outbound fetch deadline in ms, greater than 0
        \\  --outbound-max-response <SIZE>
        \\  --sqlite <FILE>       SQLite database path for zttp:sql
        \\  --trace <FILE>        Record handler I/O traces to JSONL file
        \\  --incident-log <FILE> Append runtime soundness incidents as JSONL
        \\  --replay <FILE>       Replay recorded traces and verify handler output
        \\  --test <FILE>         Run declarative handler tests from JSONL file
        \\  --no-env-check        Skip startup env var validation
        \\  --security-log <FILE> Append security events to a JSONL file
        \\  --lifecycle <MODE>    Runtime lifecycle mode
        \\  --watch               Auto-reload on source change
        \\  --prove               With --watch, gate swaps on upgrade verdict
        \\  --force-swap          With --watch, apply breaking swaps anyway
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

test "appendedServerConfig wires the embedded capability policy for enforcement" {
    // Regression for the deploy fail-open: a self-contained binary must enforce
    // the proven egress/env/cache/sql allowlist embedded in its payload (section
    // 4), not fall back to the allow-all stub. The egress allowlist proves a
    // single host; the deployed config must restrict to exactly that host.
    const payload = self_extract.Payload{
        .bytecode = &.{},
        .dep_bytecodes = &.{},
        .contract_json = null,
        .policy = .{ .egress = .{ .enabled = true, .values = &[_][]const u8{"https://api.allowed.example:443"} } },
        .policy_strings = &.{},
        .policy_section_sha256 = @as([32]u8, @splat(0x5a)),
        .attestation_jws = null,
    };
    const config = appendedServerConfig(&payload);
    try std.testing.expect(config.runtime_config.outbound_http_enabled);
    const policy = config.runtime_config.dev_capability_policy orelse return error.EmbeddedPolicyNotWired;
    try std.testing.expect(policy.allowsEgressEndpoint("https://api.allowed.example:443"));
    try std.testing.expect(!policy.allowsEgressEndpoint("https://evil.example:443"));
    try std.testing.expectEqualSlices(u8, &payload.policy_section_sha256, &config.policy_section_sha256.?);

    const disabled_payload = self_extract.Payload{
        .bytecode = &.{},
        .dep_bytecodes = &.{},
        .contract_json = null,
        .policy = .{},
        .policy_strings = &.{},
        .policy_section_sha256 = @as([32]u8, @splat(0)),
        .attestation_jws = null,
    };
    try std.testing.expect(!appendedServerConfig(&disabled_payload).runtime_config.outbound_http_enabled);
}

test "parseCommonServeFlag: -p consumes next arg as port" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{ "-p", "4242" };
    var i: usize = 0;
    try std.testing.expect(try parseCommonServeFlag(argv[0], &i, &argv, &config));
    try std.testing.expectEqual(@as(u16, 4242), config.port);
    try std.testing.expectEqual(@as(usize, 1), i);
}

test "debug panic env default does not override explicit serve flag" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };

    applyDebugPanicPathDefault(&config, "/env");
    try std.testing.expectEqualStrings("/env", config.runtime_config.debug_panic_path.?);

    config.runtime_config.debug_panic_path = "/flag";
    applyDebugPanicPathDefault(&config, "/env");
    try std.testing.expectEqualStrings("/flag", config.runtime_config.debug_panic_path.?);

    applyDebugPanicPathDefault(&config, null);
    try std.testing.expectEqualStrings("/flag", config.runtime_config.debug_panic_path.?);
}

test "parseServeArgs parses internal debug panic path flag" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const config = (try parseServeArgs(arena.allocator(), &.{ "handler.ts", "--_debug-panic-path", "/flag" })).config;
    try std.testing.expectEqualStrings("/flag", config.runtime_config.debug_panic_path.?);
}

test "serve outside a project listens on port 3000" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const config = (try parseServeArgs(arena.allocator(), &.{"handler.ts"})).config;
    try std.testing.expectEqual(@as(u16, 3000), config.port);
}

test "every serve_value_flags entry is a value flag in applyServeFlags" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    for (shared.serve_value_flags) |flag| {
        var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
        var handler_set = false;
        var flags = ServeFeatureFlags{};
        // A value flag with no value fails in takeArg; an unknown flag fails
        // with UnknownOption and a flag without a value succeeds.
        if (applyServeFlags(arena.allocator(), &.{flag}, &config, &handler_set, &flags, null)) |_| {
            return error.FlagTakesNoValue;
        } else |err| try std.testing.expect(err != error.UnknownOption);
    }
}

test "parseServeArgs finds the handler path after --_debug-panic-path" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const request = try parseServeArgs(arena.allocator(), &.{ "--_debug-panic-path", "/x", "handler.ts" });
    try std.testing.expectEqualStrings("handler.ts", request.flags.entry_path.?);
}

test "debug panic path flag is refused in ReleaseFast and ReleaseSmall configurations" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{ "--_debug-panic-path", "/x" };
    inline for (.{ std.lang.Optimize.fast, std.lang.Optimize.small }) |mode| {
        var i: usize = 0;
        try std.testing.expectError(
            error.DebugPanicPathNeedsDebugOrSafeBuild,
            parseDebugPanicPathFlag(mode, &config, &i, &argv),
        );
        try std.testing.expect(config.runtime_config.debug_panic_path == null);
    }
    var i: usize = 0;
    try parseDebugPanicPathFlag(.safe, &config, &i, &argv);
    try std.testing.expectEqualStrings("/x", config.runtime_config.debug_panic_path.?);
}

test "parseServeArgs refuses a zero outbound timeout" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    try std.testing.expectError(
        error.InvalidOutboundTimeout,
        parseServeArgs(arena.allocator(), &.{ "handler.ts", "--outbound-timeout-ms", "0" }),
    );
    const config = (try parseServeArgs(arena.allocator(), &.{ "handler.ts", "--outbound-timeout-ms", "1" })).config;
    try std.testing.expectEqual(@as(u32, 1), config.runtime_config.outbound_timeout_ms);
}

test "parseServeArgs reads the developer flags from flag positions only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const flagged = (try parseServeArgs(arena.allocator(), &.{ "handler.ts", "--watch", "--prove", "--force-swap" })).flags;
    try std.testing.expect(flagged.watch_enabled);
    try std.testing.expect(flagged.prove_enabled);
    try std.testing.expect(flagged.force_swap);

    const valued = try parseServeArgs(arena.allocator(), &.{ "handler.ts", "--host", "--prove", "--static", "--force-swap" });
    try std.testing.expectEqualStrings("--prove", valued.config.host);
    try std.testing.expectEqualStrings("--force-swap", valued.config.static_dir.?);
    try std.testing.expect(!valued.flags.watch_enabled);
    try std.testing.expect(!valued.flags.prove_enabled);
    try std.testing.expect(!valued.flags.force_swap);

    try std.testing.expectError(error.InvalidPoolSize, parseServeArgs(arena.allocator(), &.{ "handler.ts", "--pool", "--watch" }));
}

test "every retired module is refused at startup, directly and through a local dependency" {
    const allocator = std.testing.allocator;
    const specifiers = retired_authority.retired_modules.keys();
    try std.testing.expectEqual(@as(usize, 8), specifiers.len);
    for (specifiers) |specifier| {
        const direct = try allocator.print("import {{ use }} from \"{s}\";\n" ++
            "function handler(req: Request): Response {{ return Response.text(\"ok\"); }}\n", .{specifier});
        defer allocator.free(direct);
        {
            // The command retains parsed configuration for its process lifetime.
            var command_arena = std.heap.ArenaAllocator.init(allocator);
            defer command_arena.deinit();
            try std.testing.expectError(error.SourceRefused, serveCommand(command_arena.allocator(), &.{ "--eval", direct }));
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const helper = try allocator.print("import {{ use }} from \"{s}\";\nexport function retired(): number {{ return 1; }}\n", .{specifier});
        defer allocator.free(helper);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = helper });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data =
            \\import { retired } from "./dep.ts";
            \\function handler(req: Request): Response { retired(); return Response.text("ok"); }
        });
        const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
        defer allocator.free(handler_path);
        var command_arena = std.heap.ArenaAllocator.init(allocator);
        defer command_arena.deinit();
        try std.testing.expectError(error.SourceRefused, serveCommand(command_arena.allocator(), &.{ handler_path, "--pool", "3" }));
    }
}

test "serve refuses an -e source with a parse error" {
    // No semicolon after the return: ZTS047.
    const source = "function handler(req: Request): Response { return Response.json({ ok: true }) }";
    var command_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer command_arena.deinit();
    try std.testing.expectError(error.SourceRefused, serveCommand(command_arena.allocator(), &.{ "--eval", source }));
}

test "serve refuses a handler that its configured policy does not allow" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/handler.ts\",\"policy\":\"policy.json\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "policy.json",
        .data = "{\"env\":{\"allow\":[\"APP_NAME\"]}}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "src/handler.ts",
        .data =
        \\import { env } from "zttp:env";
        \\
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  const value = env("OTHER_NAME") ?? "fallback";
        \\  return Response.json({ value: value });
        \\}
        ,
    });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "src/handler.ts", allocator);
    defer allocator.free(handler_path);
    try std.testing.expectError(
        error.SourceRefused,
        serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card),
    );
}

test "serve refuses a project handler that the check refuses before it runs the source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/handler.ts\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "src/handler.ts",
        .data =
        \\function handler(req) {
        \\    return Response.text("ok");
        \\}
        ,
    });

    var command_arena = std.heap.ArenaAllocator.init(allocator);
    defer command_arena.deinit();
    try std.testing.expectError(error.SourceRefused, serveCommand(command_arena.allocator(), &.{}));
}

test "serve installs the checked configured policy for a computed env key" {
    if (!feature_options.enable_live_reload) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/handler.ts\",\"policy\":\"policy.json\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "policy.json",
        .data = "{\"env\":{\"allow\":[\"APP_NAME\"]}}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "src/handler.ts",
        .data =
        \\import { env } from "zttp:env";
        \\export function handler(req: Request): Proof<Response, "deterministic"> {
        \\  env(req.method);
        \\  return Response.text("checked");
        \\}
        ,
    });

    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "src/handler.ts", allocator);
    defer allocator.free(handler_path);
    var checked = try serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card);
    defer checked.deinit(allocator);

    var config = ServerConfig{
        .handler = .{ .checked_file = &checked.source.? },
        .runtime_config = .{},
    };
    applyCheckedServePolicy(&config, &checked);

    const installed = config.runtime_config.dev_capability_policy orelse
        return error.EmbeddedPolicyNotWired;
    try std.testing.expect(installed.env.enabled);
    try std.testing.expect(installed.env.allows("APP_NAME"));
    try std.testing.expect(!installed.env.allows("OTHER_NAME"));
    try std.testing.expect(config.runtime_config.runtime_policy_index_required);
}

test "the serve check returns the entry bytes that it read" {
    if (!feature_options.enable_live_reload) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "function handler(req: Request): Response { return Response.text(\"old\"); }" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);

    var checked = try serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card);
    defer checked.deinit(allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "function handler(req: Request): Response { return Response.text(\"new\"); }" });

    const source = checked.source orelse return error.TestExpectedSource;
    try std.testing.expectEqualStrings("function handler(req: Request): Response { return Response.text(\"old\"); }", source.bytes);
    try std.testing.expectEqualStrings(handler_path, source.path);
}

test "parseCommonServeFlag: returns false for unrelated flag" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{"--eval"};
    var i: usize = 0;
    try std.testing.expect(!try parseCommonServeFlag(argv[0], &i, &argv, &config));
    try std.testing.expectEqual(@as(usize, 0), i);
}

test "classifyAppendedInvocation dispatches metadata commands before serve" {
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .attest), std.meta.activeTag(classifyAppendedInvocation(&.{"attest"})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .version), std.meta.activeTag(classifyAppendedInvocation(&.{"version"})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .version), std.meta.activeTag(classifyAppendedInvocation(&.{"--version"})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .help), std.meta.activeTag(classifyAppendedInvocation(&.{"help"})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .help), std.meta.activeTag(classifyAppendedInvocation(&.{"--help"})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .serve), std.meta.activeTag(classifyAppendedInvocation(&.{})));
    try std.testing.expectEqual(@as(std.meta.Tag(AppendedInvocation), .serve), std.meta.activeTag(classifyAppendedInvocation(&.{ "-p", "3001" })));

    switch (classifyAppendedInvocation(&.{"serve"})) {
        .unknown_positional => |arg| try std.testing.expectEqualStrings("serve", arg),
        else => return error.ExpectedUnknownPositional,
    }
    switch (classifyAppendedInvocation(&.{ "attest", "extra" })) {
        .unknown_positional => |arg| try std.testing.expectEqualStrings("extra", arg),
        else => return error.ExpectedUnknownPositional,
    }
}

test "serveAppended argv rejects unknown positional args" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    try std.testing.expectError(error.UnknownArgument, parseAppendedServeArgs(&.{ "-p", "3001", "extra" }, &config, false));
    try std.testing.expectEqual(@as(u16, 3001), config.port);
}

test "serveAppended argv accepts an incident log" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    try parseAppendedServeArgs(&.{ "--incident-log", "incidents.jsonl" }, &config, false);
    try std.testing.expectEqualStrings("incidents.jsonl", config.runtime_config.incident_log_path.?);
}

test "serveAppended argv rejects unknown options" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    try std.testing.expectError(error.UnknownOption, parseAppendedServeArgs(&.{"--bogus"}, &config, false));
}

test "parseCommonServeFlag: missing value returns error" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{"-p"};
    var i: usize = 0;
    try std.testing.expectError(error.MissingPortValue, parseCommonServeFlag(argv[0], &i, &argv, &config));
}

test "parseCommonServeFlag: --lifecycle parses known value" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{ "--lifecycle", "ephemeral" };
    var i: usize = 0;
    try std.testing.expect(try parseCommonServeFlag(argv[0], &i, &argv, &config));
    try std.testing.expectEqual(contract_runtime.PoolingPolicy.ephemeral, config.lifecycle_override.?);
}

test "parseCommonServeFlag: --lifecycle rejects unknown value" {
    var config = ServerConfig{ .handler = .{ .inline_code = "" }, .runtime_config = .{} };
    const argv = [_][]const u8{ "--lifecycle", "nonsense" };
    var i: usize = 0;
    try std.testing.expectError(error.InvalidLifecycleValue, parseCommonServeFlag(argv[0], &i, &argv, &config));
}

test "formatAddressInUse names the port and the remedy" {
    var buf: [160]u8 = undefined;
    const line = try formatAddressInUse(&buf, 3000);
    // Must name the actual port and tell the user how to recover, instead of
    // the bare error.AddressInUse that read like a crash after the proof card.
    try std.testing.expect(std.mem.find(u8, line, "3000") != null);
    try std.testing.expect(std.mem.find(u8, line, "already in use") != null);
    try std.testing.expect(std.mem.find(u8, line, "with -p <PORT>") != null);
    // zttp serve and zttp dev share this line, so it names neither command.
    try std.testing.expect(std.mem.find(u8, line, "zttp dev") == null);
}

test "replay exit codes distinguish verification failures from invalid fixtures" {
    try std.testing.expectEqual(@as(u8, 1), replayExitCode(error.ReplayVerificationFailed));
    try std.testing.expectEqual(@as(u8, 2), replayExitCode(error.InvalidReplayFixture));
    try std.testing.expectEqual(@as(u8, 2), replayExitCode(error.InvalidTraceJson));
    try std.testing.expectEqual(@as(u8, 2), replayExitCode(error.InvalidTraceEntry));
    try std.testing.expectEqual(@as(u8, 2), replayExitCode(error.FileNotFound));
}

test "the runtime help lists every verb the runtime dispatches" {
    // This binary's dispatch is small enough not to need a command table.
    for (dispatched_verbs) |verb| {
        var needle: [48]u8 = undefined;
        const line = try std.fmt.bufPrint(&needle, "  zttp-runtime {s}", .{verb});
        std.testing.expect(std.mem.find(u8, runtime_help_text, line) != null) catch |err| {
            std.debug.print("runtime help does not list `zttp-runtime {s}`\n", .{verb});
            return err;
        };
    }
}

test "parseServeArgs frees prepared eval and project without leaking across duplicates and errors" {
    const allocator = std.testing.allocator;
    const valid_a = "function handler(req) { return Response.text(\"a\"); }";
    const valid_b = "function handler(req) { return Response.text(\"b\"); }";
    const refused = "function handler(req: any): Response { return Response.text(\"bad\"); }";

    // Single -e cleans up cleanly via ServeRequest.deinit.
    {
        var req = try parseServeArgs(allocator, &.{ "-e", valid_a });
        defer req.deinit(allocator);
        try std.testing.expectEqualStrings(valid_a, req.config.handler.prepared_eval.code);
    }

    // Duplicate -e must not leak the overwritten buffer.
    {
        var req = try parseServeArgs(allocator, &.{ "-e", valid_a, "-e", valid_b });
        defer req.deinit(allocator);
        try std.testing.expectEqualStrings(valid_b, req.config.handler.prepared_eval.code);
    }

    // Positional file path after -e overwrites prepared_eval without leaking it,
    // and ServeRequest.deinit frees the discovered ProjectConfig as well.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "zttp.json",
            .data = "{\"entry\":\"handler.ts\"}",
        });
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "handler.ts",
            .data = valid_a,
        });
        const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
        defer allocator.free(handler_path);

        var req = try parseServeArgs(allocator, &.{ "-e", valid_a, handler_path });
        defer req.deinit(allocator);
        try std.testing.expectEqualStrings(handler_path, req.flags.entry_path.?);
        try std.testing.expect(req.project != null);
    }

    // Error after -e must not leak the already-allocated eval buffer.
    try std.testing.expectError(
        error.UnknownOption,
        parseServeArgs(allocator, &.{ "-e", valid_a, "--unknown-flag" }),
    );
    try std.testing.expectError(
        error.SourceRefused,
        parseServeArgs(allocator, &.{ "-e", valid_a, "-e", refused }),
    );
}

test "artifactDetectFailureMessage distinguishes UnreadableSelf from plain runtime" {
    var buf: [256]u8 = undefined;
    const msg = artifactDetectFailureMessage(error.UnreadableSelf, &buf);
    try std.testing.expect(std.mem.find(u8, msg, "read permissions") != null);
    try std.testing.expect(std.mem.find(u8, msg, "Refusing to start") != null);
}
