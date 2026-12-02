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
const zts = @import("zts");
const self_extract = @import("self_extract.zig");
const live_reload_mod = @import("runtime_features.zig").live_reload;
const serve_policy = @import("serve_policy.zig");
const shared = @import("cli_shared.zig");
const runtime_config_mod = @import("runtime_config.zig");

const embedded_handler = @import("embedded_handler");

pub fn main(init: std.process.Init.Minimal) !void {
    var debug_alloc: if (builtin.mode == .debug) std.heap.SafeAllocator else void =
        if (builtin.mode == .debug) .init(std.heap.page_allocator, .{}) else {};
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

    // Bare `zttp-runtime <handler>` serves the handler.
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

    var configured_policy = switch (config.handler) {
        .file_path => |path| try serve_policy.configuredPolicy(
            allocator,
            path,
            if (request.project) |*project| project else null,
        ),
        else => null,
    };
    defer if (configured_policy) |*policy| policy.deinit(allocator);
    var checked_policy: ?serve_policy.CheckedPolicy = null;
    defer if (checked_policy) |*policy| policy.deinit(allocator);
    if (configured_policy) |*policy| {
        const handler_path = switch (config.handler) {
            .file_path => |path| path,
            else => unreachable,
        };
        checked_policy = try serve_policy.validateConfiguredPolicy(
            allocator,
            handler_path,
            config.runtime_config.sqlite_path,
            policy.source,
        );
        applyCheckedServePolicy(&config, &checked_policy.?);
    }

    // Source analysis must run before replay, fixture execution,
    // watching, or pool initialization can exercise recorded authority.
    try validateSourceAuthority(allocator, config);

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
            .file_path => |path| path,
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
                .sql_schema_path = config.runtime_config.sqlite_path,
                .policy_path = if (configured_policy) |*policy| policy.path else null,
            },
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

fn validateSourceAuthority(allocator: std.mem.Allocator, config: ServerConfig) !void {
    switch (config.handler) {
        .file_path, .inline_code, .prepared_eval => {
            const source = try @import("handler_loader.zig").load(allocator, config.handler);
            defer allocator.free(source.code);
            const options: zts.pipeline.ExtractContractOptions = .{
                .strict = false,
                .module_scan = refuseRetiredSourceImports,
                .read_file = zts.file_io.readFileForModuleGraph,
            };
            var contract = (if (config.handler == .file_path)
                zts.pipeline.extractContract(allocator, source.code, source.filename, options)
            else
                zts.pipeline.extractPreparedEvalContract(allocator, source.code, source.filename, options)) catch |err| {
                if (err != error.ParseError) return err;
                printParseRefusal(allocator, source.code, source.filename);
                return error.SourceRefused;
            };
            defer contract.deinit(allocator);
            if (retired_authority.first(retired_authority.contractFacts(&contract))) |feature| {
                if (!builtin.is_test) {
                    std.log.err("Source uses retired runtime authority: {s}", .{feature.sentence()});
                }
                return error.UnsupportedRuntimeAuthority;
            }
        },
        else => {},
    }
}

/// `extractContract` refuses a parse failure with an error and no text. Parse
/// the source again and print each error with its code and location.
fn printParseRefusal(allocator: std.mem.Allocator, source: []const u8, filename: []const u8) void {
    if (renderParseRefusal(allocator, source, filename) catch null) |rendered| {
        defer allocator.free(rendered);
        std.debug.print("{s}", .{rendered});
        return;
    }
    // A parse error in a local dependency does not recur in this file.
    std.debug.print("zttp serve: parse error in {s} or a file it imports. Run `zttp check` for the diagnostics.\n", .{filename});
}

fn renderParseRefusal(allocator: std.mem.Allocator, source: []const u8, filename: []const u8) !?[]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var frontend: zts.DirectCheckSource = undefined;
    if (zts.classifySourcePath(filename) == .virtual_typescript) {
        try frontend.initPreparedEvalInPlace(allocator, allocator, source, filename);
    } else {
        try frontend.initCompileInPlace(allocator, allocator, source, filename);
    }
    defer frontend.deinit();
    if (frontend.parse_outcome != .parser_refused) return null;
    try zts.DiagnosticProjection.writeParseErrors(frontend.sourceView(), frontend.parserErrors(), &aw.writer);
    return try aw.toOwnedSlice();
}

/// Contract projection omits unresolved imports. Inspect the existing parsed
/// imports first, including each local dependency, before startup creates a pool.
fn refuseRetiredSourceImports(view: zts.IrView) anyerror!void {
    for (0..view.nodeCount()) |index| {
        const node: u32 = @intCast(index);
        if (view.getTag(node) != .import_decl) continue;
        const declaration = view.getImportDecl(node) orelse continue;
        const specifier = view.getString(declaration.module_idx) orelse continue;
        if (retired_authority.isRetiredModule(specifier)) return error.UnsupportedRuntimeAuthority;
    }
}

fn applyCheckedServePolicy(config: *ServerConfig, checked: *const serve_policy.CheckedPolicy) void {
    config.runtime_config.dev_capability_policy = engine.contractRuntimePolicy(
        &checked.contract,
        &checked.policy,
    );
    config.runtime_config.runtime_policy_index_required =
        engine.contractRequiresRuntimePolicyIndex(&checked.contract);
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
    watch_enabled: bool = false,
    prove_enabled: bool = false,
    force_swap: bool = false,
};

/// One parsed `serve` command line. `ServeRequest` owns `project` and any
/// `.prepared_eval.code` buffer allocated for `-e` / `--eval`; `config`
/// borrows strings from both, so `deinit` must run after `Server.deinit()`.
const ServeRequest = struct {
    config: ServerConfig,
    flags: ServeFeatureFlags,
    project: ?project_config_mod.ProjectConfig,

    pub fn deinit(self: *ServeRequest, allocator: std.mem.Allocator) void {
        freePreparedEval(allocator, &self.config);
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
        else if (project) |*cfg|
            .{ .file_path = cfg.entry }
        else
            .{ .inline_code = "" },
        .runtime_config = .{},
    };
    errdefer freePreparedEval(allocator, &config);

    if (project) |*cfg| {
        config.port = cfg.port;
        config.host = cfg.host;
        config.static_dir = cfg.static_dir;
        config.runtime_config.sqlite_path = cfg.sqlite;
        config.runtime_config.outbound_http_enabled = cfg.outbound_http;
        if (cfg.outbound_hosts.len > 1) return error.UnsupportedMultipleOutboundHosts;
        if (cfg.outbound_hosts.len == 1) {
            config.runtime_config.outbound_allow_host = cfg.outbound_hosts[0];
        }
    }

    var flags = ServeFeatureFlags{};
    var handler_set = has_embedded or project != null;
    try applyServeFlags(allocator, argv, &config, &handler_set, &flags, null);

    if (!handler_set) {
        std.log.err("No handler specified. Use `zttp init`, `zttp serve <file>`, or build with -Dhandler=<path>.", .{});
        return error.NoHandler;
    }

    return .{ .config = config, .flags = flags, .project = project };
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
            config.handler = .{ .file_path = arg };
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
    // Matches the curl hint printed by `zttp deploy`; -p PORT still overrides.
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
        .port = 3000,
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

fn printAppendedHelp() !void {
    const help =
        \\Usage: <binary> [options]
        \\       <binary> attest
        \\       <binary> version
        \\       <binary> help
        \\
        \\Options:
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
    try writeAllFd(std.c.STDOUT_FILENO, help);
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
    \\  zttp-runtime serve [options] [handler.ts]    Run handler
    \\  zttp-runtime attest                          Inspect embedded proof artifact
    \\  zttp-runtime version                         Show version
    \\  zttp-runtime help                            Show this help
    \\
    \\For compile and prove commands, use `zts`.
    \\For init, dev, deploy, and expert commands, use `zttp`.
    \\
;

fn printServeHelp() !void {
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

    const config = (try parseServeArgs(arena.allocator(), &.{ "--_debug-panic-path", "/x", "handler.ts" })).config;
    try std.testing.expectEqualStrings("handler.ts", config.handler.file_path);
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

test "every retired module refuses supported startup modes" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { specifier: []const u8, symbol: []const u8 }{
        .{ .specifier = "zttp:durable", .symbol = "run" },
        .{ .specifier = "zttp:workflow", .symbol = "call" },
        .{ .specifier = "zttp:queue", .symbol = "send" },
        .{ .specifier = "zttp:scope", .symbol = "scope" },
        .{ .specifier = "zttp:io", .symbol = "parallel" },
        .{ .specifier = "zttp:service", .symbol = "serviceCall" },
        .{ .specifier = "zttp:ledger", .symbol = "balance" },
        .{ .specifier = "zttp:tool", .symbol = "toolInput" },
    };
    for (cases) |case| {
        const source = try allocator.print("import {{ {s} }} from \"{s}\";\n" ++
            "function handler(req) {{ return Response.text(\"ok\"); }}\n", .{ case.symbol, case.specifier });
        defer allocator.free(source);
        const modes = [_][]const []const u8{
            &.{ "--pool", "3" },
            &.{ "--replay", "missing-retired-replay.jsonl" },
            &.{ "--test", "missing-retired-test.jsonl" },
            &.{ "--watch", "--pool", "3" },
        };
        for (modes) |mode| {
            // The internal runtime rejects watch mode before source processing.
            if (std.mem.eql(u8, mode[0], "--watch") and !feature_options.enable_live_reload) continue;
            // The command retains parsed configuration for its process lifetime.
            var command_arena = std.heap.ArenaAllocator.init(allocator);
            defer command_arena.deinit();
            var args: std.ArrayList([]const u8) = .empty;
            defer args.deinit(allocator);
            try args.appendSlice(allocator, &.{ "--eval", source });
            try args.appendSlice(allocator, mode);
            try std.testing.expectError(error.UnsupportedRuntimeAuthority, serveCommand(command_arena.allocator(), args.items));
        }
    }
    try validateSourceAuthority(std.testing.allocator, .{ .handler = .{ .inline_code = "function handler(req) { return Response.text(\"ok\"); }" } });
}

test "source startup reports a parse refusal as SourceRefused and renders its code" {
    const allocator = std.testing.allocator;
    // No semicolon after the return: ZTS047.
    const source = "function handler(req) { return Response.json({ ok: true }) }";
    try std.testing.expectError(
        error.SourceRefused,
        validateSourceAuthority(allocator, .{ .handler = .{ .inline_code = source } }),
    );
    const text = (try renderParseRefusal(allocator, source, "<eval>")).?;
    defer allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "ZTS047") != null);
    try std.testing.expect(std.mem.find(u8, text, "<eval>:1:") != null);
}

test "source startup refuses retired authority in a local dependency" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { specifier: []const u8, symbol: []const u8 }{
        .{ .specifier = "zttp:durable", .symbol = "run" },
        .{ .specifier = "zttp:workflow", .symbol = "call" },
        .{ .specifier = "zttp:queue", .symbol = "send" },
        .{ .specifier = "zttp:scope", .symbol = "scope" },
        .{ .specifier = "zttp:io", .symbol = "parallel" },
        .{ .specifier = "zttp:service", .symbol = "serviceCall" },
        .{ .specifier = "zttp:ledger", .symbol = "balance" },
        .{ .specifier = "zttp:tool", .symbol = "toolInput" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const helper = try allocator.print("import {{ {s} }} from \"{s}\";\nexport function retired() {{ return 1; }}\n", .{ case.symbol, case.specifier });
        defer allocator.free(helper);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = helper });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data =
            \\import { retired } from "./dep.ts";
            \\function handler(req) { retired(); return Response.text("ok"); }
        });
        const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
        defer allocator.free(handler_path);
        var command_arena = std.heap.ArenaAllocator.init(allocator);
        defer command_arena.deinit();
        try std.testing.expectError(
            error.UnsupportedRuntimeAuthority,
            serveCommand(command_arena.allocator(), &.{ handler_path, "--pool", "3" }),
        );
    }
}

test "source startup reports a sound-mode violation before a retired module" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "handler.ts",
        .data =
        \\import { run } from "zttp:durable";
        \\function handler(req: Request): Response {
        \\  const port: number = "bad";
        \\  return Response.text(String(port));
        \\}
        ,
    });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    try std.testing.expectError(
        error.SoundModeViolation,
        validateSourceAuthority(allocator, .{ .handler = .{ .file_path = handler_path } }),
    );
}

test "serve policy validation never bypasses a configured policy" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "handler.ts",
        .data =
        \\import { env } from "zttp:env";
        \\
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  const value = env("OTHER_NAME") ?? "fallback";
        \\  return Response.json({ value: value });
        \\}
        ,
    });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    const config = ServerConfig{
        .handler = .{ .file_path = handler_path },
        .runtime_config = .{},
    };

    const expected_error = if (feature_options.enable_live_reload)
        error.PolicyViolation
    else
        error.PolicyValidationUnavailable;
    try std.testing.expectError(
        expected_error,
        serve_policy.validateConfiguredPolicy(
            allocator,
            handler_path,
            config.runtime_config.sqlite_path,
            "{\"env\":{\"allow\":[\"APP_NAME\"]}}",
        ),
    );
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
    var discovered = (try serve_policy.configuredPolicy(allocator, handler_path, null)) orelse
        return error.TestExpectedPolicy;
    defer discovered.deinit(allocator);
    var checked = try serve_policy.validateConfiguredPolicy(
        allocator,
        handler_path,
        null,
        discovered.source,
    );
    defer checked.deinit(allocator);

    var config = ServerConfig{
        .handler = .{ .file_path = handler_path },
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
        try std.testing.expectEqualStrings(handler_path, req.config.handler.file_path);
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
