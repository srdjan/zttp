const std = @import("std");
const zts = @import("zts");
const zts_cli = @import("zts_cli");
const registry_mod = @import("../registry/registry.zig");
const ui_payload = @import("../ui_payload.zig");
const json_writer = @import("../providers/json_writer.zig");

pub const default_output_limit: usize = 256 * 1024;
/// Preserve the tool preparation boundary before runtime parsing and shared atoms.
pub fn admitToolSource(allocator: std.mem.Allocator, source: []const u8, path: []const u8) !void {
    switch (zts.classifySourcePath(path)) {
        .unsupported, .virtual_typescript => return error.UnsupportedSourceExtension,
        .typescript => {},
    }
    if (try zts.checkSourceAdmission(allocator, source)) |failure| {
        zts.logAdmissionFailure(source, failure);
        return zts.prepareErrorForAdmissionFailure(failure);
    }
}

/// Maximum provider-visible bytes for a replayable preview or structured
/// digest. Exact proof-bearing results deliberately do not use this cap.
pub const max_projected_tool_result_bytes: usize = 8 * 1024;

/// Bytes retained from each side of stdout and stderr in a process digest.
/// JSON escaping can expand every byte to six bytes, so this keeps the complete
/// envelope below `max_projected_tool_result_bytes` even for control bytes.
const process_preview_side_bytes: usize = 512;

/// Largest result body the expert loop can retain in the next model turn.
/// Keep hole-tool output below this cap so a published frame always leads to a
/// fill result whose complete proposed content reaches the model.
pub const max_hole_tool_result_bytes: usize = 32 * 1024;

/// The source limit shared by the hole publisher and filler. It reserves room
/// for a replacement expression, ordinary result metadata, and JSON escaping
/// of both the original source and the proposed content. The fill tool also
/// checks the final serialized result because verification detail is variable.
const max_hole_result_metadata_bytes: usize = 1024;
const max_json_string_expansion: usize = 2;
const min_hole_expression_bytes: usize = 256;
const max_hole_serialized_content_bytes =
    (max_hole_tool_result_bytes - max_hole_result_metadata_bytes) / max_json_string_expansion;
pub const max_hole_handler_source_bytes: usize =
    max_hole_serialized_content_bytes - min_hole_expression_bytes;

/// The largest expression that can replace a hole in `source_len` bytes while
/// keeping the full proposed-content result inside `max_hole_tool_result_bytes`.
/// This deliberately treats the source as remaining intact, which is stricter
/// than the six-byte `hole()` replacement and keeps the boundary simple.
pub fn maxHoleExpressionBytes(source_len: usize) usize {
    if (source_len >= max_hole_serialized_content_bytes) return 0;
    return max_hole_serialized_content_bytes - source_len;
}

pub fn holeReplacementFitsOutput(source_len: usize, expression_len: usize) bool {
    return source_len <= max_hole_handler_source_bytes and
        expression_len <= maxHoleExpressionBytes(source_len);
}

pub const CommandOutcome = struct {
    ok: bool,
    exit_code: ?u8,
    term: []const u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *CommandOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.term);
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = .{
            .ok = false,
            .exit_code = null,
            .term = &.{},
            .stdout = &.{},
            .stderr = &.{},
        };
    }
};

/// Return the current working directory as an absolute path.
///
/// `std.fs.path.resolve(&.{"."})` in zig 0.16 does not expand "." against
/// the real cwd, so we reach through `realPathFileAlloc`. The sentinel is
/// stripped so callers free with the same allocator they use for every
/// other string they own.
pub fn realCwd(allocator: std.mem.Allocator) ![]u8 {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const cwd_z = try std.Io.Dir.realPathFileAlloc(std.Io.Dir.cwd(), io_backend.io(), ".", allocator);
    defer allocator.free(cwd_z);
    return try allocator.dupe(u8, cwd_z);
}

pub fn workspaceRoot(allocator: std.mem.Allocator) ![]u8 {
    return realCwd(allocator) catch try std.fs.path.resolve(allocator, &.{"."});
}

fn realPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const path_z = try std.Io.Dir.realPathFileAlloc(std.Io.Dir.cwd(), io_backend.io(), path, allocator);
    defer allocator.free(path_z);
    return try allocator.dupe(u8, path_z);
}

pub fn resolveInsideWorkspace(
    allocator: std.mem.Allocator,
    root: []const u8,
    requested_path: []const u8,
) ![]u8 {
    const root_real = realPathAlloc(allocator, root) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.PathOutsideWorkspace,
        else => return err,
    };
    defer allocator.free(root_real);
    const root_lexical = if (std.fs.path.isAbsolute(root))
        try std.fs.path.resolve(allocator, &.{root})
    else
        try allocator.dupe(u8, root_real);
    defer allocator.free(root_lexical);

    const resolved = if (std.fs.path.isAbsolute(requested_path))
        try std.fs.path.resolve(allocator, &.{requested_path})
    else
        try std.fs.path.resolve(allocator, &.{ root_real, requested_path });
    defer allocator.free(resolved);

    const lexical_root = if (isPathInsideRoot(root_real, resolved))
        root_real
    else if (isPathInsideRoot(root_lexical, resolved))
        root_lexical
    else
        return error.PathOutsideWorkspace;
    const canonical = try resolveCanonicalTargetInsideWorkspace(allocator, root_real, resolved);
    errdefer allocator.free(canonical);
    // The deny list reads the path below the root both as named and as resolved,
    // so a symlink can neither hide a secret nor rename one.
    if (isSecretPath(relativeToRoot(lexical_root, resolved)) or isSecretPath(relativeToRoot(root_real, canonical))) {
        return error.SecretPath;
    }
    return canonical;
}

fn resolveCanonicalTargetInsideWorkspace(
    allocator: std.mem.Allocator,
    root_real: []const u8,
    lexical_target: []const u8,
) ![]u8 {
    var current_len = lexical_target.len;
    while (current_len > 0) {
        const current = lexical_target[0..current_len];
        const current_real = realPathAlloc(allocator, current) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                const parent = std.fs.path.dirname(current) orelse return error.PathOutsideWorkspace;
                if (parent.len >= current_len) return error.PathOutsideWorkspace;
                current_len = parent.len;
                continue;
            },
            else => return err,
        };
        defer allocator.free(current_real);

        if (!isPathInsideRoot(root_real, current_real)) return error.PathOutsideWorkspace;
        if (current_len == lexical_target.len) return try allocator.dupe(u8, current_real);

        var suffix = lexical_target[current_len..];
        if (suffix.len > 0 and suffix[0] == std.fs.path.sep) suffix = suffix[1..];
        const resolved = try std.fs.path.resolve(allocator, &.{ current_real, suffix });
        errdefer allocator.free(resolved);
        if (!isPathInsideRoot(root_real, resolved)) return error.PathOutsideWorkspace;
        return resolved;
    }
    return error.PathOutsideWorkspace;
}

pub fn relativeToRoot(root: []const u8, absolute: []const u8) []const u8 {
    if (std.mem.eql(u8, root, absolute)) return ".";
    const offset = if (root[root.len - 1] == std.fs.path.sep) root.len else root.len + 1;
    return absolute[offset..];
}

pub fn isPathInsideRoot(root: []const u8, candidate: []const u8) bool {
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    if (candidate.len == root.len) return true;
    return candidate[root.len] == std.fs.path.sep;
}

/// PATH used to resolve a bare command name when the parent process has no
/// PATH of its own (e.g. a headless/cron host). Covers the common locations
/// for `rg` and `zig` on macOS/Linux.
const default_search_path = "/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin";

/// Resolve a bare command name (e.g. `rg`, `zig`) to an absolute executable
/// path using the PARENT process's PATH. `runCommand` spawns children with an
/// EMPTY environ for sandbox isolation, so a child cannot resolve a bare name
/// itself - the exec fails with FileNotFound. Resolving it here keeps the child
/// environ empty while letting the exec succeed. Returns an owned absolute
/// path, or null when the name already contains '/' (use as-is) or is not found
/// on PATH (fall back to the original name, preserving prior behavior).
fn resolveBinaryPath(allocator: std.mem.Allocator, io: std.Io, name: []const u8) !?[]u8 {
    if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return null;
    const path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else default_search_path;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        // accessAbsolute asserts an absolute path; a relative PATH entry (e.g. a
        // stray "." or "bin") would panic. Skip those - we only resolve against
        // absolute PATH dirs.
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = std.fs.path.join(allocator, &.{ dir, name }) catch continue;
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch {
            allocator.free(candidate);
            continue;
        };
        if (stat.kind != .file) {
            allocator.free(candidate);
            continue;
        }
        std.Io.Dir.accessAbsolute(io, candidate, .{ .execute = true }) catch {
            allocator.free(candidate);
            continue;
        };
        return candidate;
    }
    return null;
}

pub fn runCommand(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
) !CommandOutcome {
    return runCommandWithin(allocator, cwd, argv, null);
}

/// `runCommand` with a limit on the wall time. A child that runs past
/// `timeout_ms` is killed, and the call returns `error.Timeout`.
pub fn runCommandWithin(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
    timeout_ms: ?u32,
) !CommandOutcome {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    // The child runs with an empty environ (no PATH) for sandboxing, so resolve
    // a bare argv[0] to an absolute path up front; otherwise bare names like
    // `rg`/`zig` fail to exec with FileNotFound.
    const resolved_binary: ?[]u8 = if (argv.len > 0)
        try resolveBinaryPath(allocator, io, argv[0])
    else
        null;
    defer if (resolved_binary) |b| allocator.free(b);

    var argv_storage: ?[][]const u8 = null;
    defer if (argv_storage) |s| allocator.free(s);
    const exec_argv: []const []const u8 = if (resolved_binary) |abs| blk: {
        const s = try allocator.alloc([]const u8, argv.len);
        s[0] = abs;
        @memcpy(s[1..], argv[1..]);
        argv_storage = s;
        break :blk s;
    } else argv;

    const run_result = try std.process.run(allocator, io, .{
        .argv = exec_argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(default_output_limit),
        .stderr_limit = .limited(default_output_limit),
        .timeout = if (timeout_ms) |ms|
            (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io)
        else
            .none,
    });
    errdefer allocator.free(run_result.stdout);
    errdefer allocator.free(run_result.stderr);

    const term_text, const exit_code, const ok = switch (run_result.term) {
        .exited => |code| .{ "exited", @as(?u8, code), code == 0 },
        .signal => .{ "signal", null, false },
        .stopped => .{ "stopped", null, false },
        .unknown => .{ "unknown", null, false },
    };

    return .{
        .ok = ok,
        .exit_code = exit_code,
        .term = try allocator.dupe(u8, term_text),
        .stdout = run_result.stdout,
        .stderr = run_result.stderr,
    };
}

/// Return an owned refusal message when `relative` is a path that a workspace
/// tool must not read, or null when the read may proceed. The message never
/// carries file content.
///
/// The fixed deny list is not checked here: `resolveInsideWorkspace` refuses a
/// secret path before any tool reaches this call, whatever git says. This runs
/// `git check-ignore -v -- <relative>` in the workspace root. Exit 0 means
/// ignored and the tool refuses, naming the matching pattern and its source.
/// Any other result reads.
///
/// `runCommand` runs git with an empty environment and no HOME, so the global
/// git excludes file does not apply. A workspace nested inside a parent
/// repository that ignores it reads every file as ignored.
pub fn ignoredRefusal(
    allocator: std.mem.Allocator,
    root: []const u8,
    relative: []const u8,
    comptime tool_name: []const u8,
) !?[]u8 {
    const argv = [_][]const u8{ "git", "check-ignore", "-v", "--", relative };
    const maybe_outcome: ?CommandOutcome = runCommand(allocator, root, &argv) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (maybe_outcome) |outcome_value| {
        var outcome = outcome_value;
        defer outcome.deinit(allocator);
        if (outcome.exit_code) |code| {
            if (code == 0) {
                const line_end = std.mem.findScalar(u8, outcome.stdout, '\n') orelse outcome.stdout.len;
                const line = outcome.stdout[0..line_end];
                const match = line[0 .. std.mem.findScalar(u8, line, '\t') orelse line.len];
                return try allocator.print(tool_name ++ ": path is ignored by git and is not readable (source:line:pattern {s})\n", .{match});
            }
        }
    }
    return null;
}

/// Fixed deny list: `.env`, `.env.*`, `*.pem`, `*.key`, `id_rsa*`,
/// `id_ed25519*`.
pub fn isSecretBasename(base: []const u8) bool {
    return std.mem.eql(u8, base, ".env") or
        std.mem.startsWith(u8, base, ".env.") or
        std.mem.endsWith(u8, base, ".pem") or
        std.mem.endsWith(u8, base, ".key") or
        std.mem.startsWith(u8, base, "id_rsa") or
        std.mem.startsWith(u8, base, "id_ed25519");
}

/// `isSecretBasename` applied to every component, so a file under a directory
/// such as `.env.d/` is refused too.
pub fn isSecretPath(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (isSecretBasename(part)) return true;
    return false;
}

/// Run the production check once over `source`, as `zts check --json` runs it.
/// `relative` is the workspace-relative handler path: it names the file in the
/// result and keeps output independent of the workspace root. The project's
/// policy and SQL schema are read as the CLI reads them, so `env_public` and
/// the capability rules come from the policy. `observer` sees the typed
/// verifier and flow lists while the check holds them; it runs only when the
/// check reaches the verifier, so a caller must not treat "it did not run" as
/// "nothing was found".
pub fn runProductionCheck(
    allocator: std.mem.Allocator,
    source: []const u8,
    relative: []const u8,
    observer: ?zts_cli.precompile.CheckedObserver,
) !zts_cli.precompile.CheckResult {
    const root = try workspaceRoot(allocator);
    defer allocator.free(root);
    const absolute = try resolveInsideWorkspace(allocator, root, relative);
    defer allocator.free(absolute);
    var context = try zts_cli.check_context.CheckContext.load(allocator, absolute, null);
    defer context.deinit(allocator);
    return zts_cli.precompile.runCheckOnlyFromSourceWithOptions(allocator, source, relative, checkOptions(&context, observer));
}

/// The options of one expert check: the settings of `zttp check` (schema,
/// policy, `requiredProperties`) from `context`, in JSON mode. They borrow from
/// `context`. Every expert check takes its settings here, so none can drift
/// from the CLI.
pub fn checkOptions(
    context: *const zts_cli.check_context.CheckContext,
    observer: ?zts_cli.precompile.CheckedObserver,
) zts_cli.precompile.CheckOptions {
    var options = context.options(true);
    options.observer = observer;
    return options;
}

/// Write each production diagnostic as a JSON object, separated by commas.
/// The caller owns the brackets around the list. Ids run `diag_001` onward.
pub fn writeProductionDiagnostics(
    writer: *std.Io.Writer,
    diagnostics: []const zts_cli.json_diagnostics.JsonDiagnostic,
) !void {
    for (diagnostics, 0..) |diag, i| {
        if (i > 0) try writer.writeByte(',');
        try writeProductionDiagnostic(writer, i + 1, diag);
    }
}

/// Write one production diagnostic as a JSON object with id `diag_NNN`.
pub fn writeProductionDiagnostic(
    writer: *std.Io.Writer,
    number: usize,
    diag: zts_cli.json_diagnostics.JsonDiagnostic,
) !void {
    var id_buf: [16]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "diag_{d:0>3}", .{number}) catch unreachable;
    try writer.writeAll("{\"id\":");
    try zts.writeJsonString(writer, id);
    try writer.writeAll(",\"code\":");
    try zts.writeJsonString(writer, diag.code);
    try writer.writeAll(",\"severity\":");
    try zts.writeJsonString(writer, diag.severity);
    try writer.print(",\"line\":{d},\"column\":{d},\"message\":", .{ diag.line, diag.column });
    try zts.writeJsonString(writer, diag.message);
    if (diag.suggestion) |help| {
        try writer.writeAll(",\"help\":");
        try zts.writeJsonString(writer, help);
    }
    try writer.writeByte('}');
}

/// True when the check stopped before the verifier on a file with no handler
/// that passed every earlier stage. The diagnostics list cannot tell this from
/// other early stops: the spec stage adds a ZTS500 to a handler-less file.
pub fn hasNoHandler(check: *const zts_cli.precompile.CheckResult) bool {
    return check.has_handler == false and check.parse_errors == 0 and check.link_errors == 0 and check.bool_errors == 0 and
        check.type_errors == 0 and check.strict_errors == 0;
}

/// An in-process analyzer run shaped as a finished child process, so a tool
/// keeps its `commandOutcomeToToolResult` output. Copies both streams.
pub fn inProcessOutcome(
    allocator: std.mem.Allocator,
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
) !CommandOutcome {
    const term = try allocator.dupe(u8, "exited");
    errdefer allocator.free(term);
    const out = try allocator.dupe(u8, stdout);
    errdefer allocator.free(out);
    const err = try allocator.dupe(u8, stderr);
    return .{ .ok = exit_code == 0, .exit_code = exit_code, .term = term, .stdout = out, .stderr = err };
}

/// `zts check --json` for `relative` (a path under the workspace root `absolute`
/// names), run in this process. It reads the project's SQL schema and policy as
/// the CLI does and writes no file descriptor, so it needs no `build.zig` in the
/// workspace. Exit code 1 means the check found errors or could not run.
pub fn checkJsonOutcome(
    allocator: std.mem.Allocator,
    absolute: []const u8,
    relative: []const u8,
) !CommandOutcome {
    var context = zts_cli.check_context.CheckContext.load(allocator, absolute, null) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.PolicyContextFailed => return checkFailureOutcome(allocator, relative, "configured capability policy could not be loaded"),
    };
    defer context.deinit(allocator);

    var result = zts_cli.precompile.runCheckOnlyWithOptions(allocator, relative, checkOptions(&context, null)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return checkFailureOutcome(allocator, relative, @errorName(err)),
    };
    defer result.deinit(allocator);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const contract: ?*const zts.HandlerContract = if (result.contract) |*c| c else null;
    const has_errors = result.totalErrors() > 0;
    const written = if (has_errors)
        zts_cli.json_diagnostics.writeErrorJson(&aw.writer, contract, result.json_diagnostics.items, result.proof_trace_json)
    else
        zts_cli.json_diagnostics.writeSuccessJson(&aw.writer, contract, result.json_diagnostics.items, result.proof_trace_json);
    written catch return error.OutOfMemory;
    return inProcessOutcome(allocator, if (has_errors) 1 else 0, aw.written(), "");
}

fn checkFailureOutcome(allocator: std.mem.Allocator, file: []const u8, message: []const u8) !CommandOutcome {
    const diagnostics = [_]zts_cli.json_diagnostics.JsonDiagnostic{.{
        .code = zts.DiagnosticCatalog.driverCode(.compiler_io_failure),
        .severity = "error",
        .message = message,
        .file = file,
        .line = 1,
        .column = 1,
        .suggestion = null,
    }};
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    zts_cli.json_diagnostics.writeErrorJson(&aw.writer, null, diagnostics[0..], null) catch return error.OutOfMemory;
    return inProcessOutcome(allocator, 1, aw.written(), "");
}

pub fn commandOutcomeToToolResult(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    outcome: *const CommandOutcome,
) !registry_mod.ToolResult {
    var text_buf = registry_mod.helpers.TextBuffer.init(allocator);
    defer text_buf.deinit();
    const w = text_buf.writer();

    try w.writeAll("{\"ok\":");
    try w.writeAll(if (outcome.ok) "true" else "false");
    try w.writeAll(",\"argv\":[");
    for (argv, 0..) |arg, i| {
        if (i > 0) try w.writeByte(',');
        try json_writer.writeString(w, arg);
    }
    try w.writeAll("],\"term\":");
    try json_writer.writeString(w, outcome.term);
    try w.writeAll(",\"exit_code\":");
    if (outcome.exit_code) |code| {
        try w.print("{d}", .{code});
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"stdout\":");
    try writeOutputDigest(w, outcome.stdout);
    try w.writeAll(",\"stderr\":");
    try writeOutputDigest(w, outcome.stderr);
    try w.writeAll("}\n");

    const llm_text = try text_buf.toOwnedSlice();
    errdefer allocator.free(llm_text);
    if (llm_text.len > max_projected_tool_result_bytes) {
        return error.ToolContextProjectionTooLarge;
    }

    const command = try std.mem.join(allocator, " ", argv);
    errdefer allocator.free(command);

    const title = try allocator.dupe(u8, if (argv.len > 0) argv[0] else "");
    errdefer allocator.free(title);
    const stdout_copy = try allocator.dupe(u8, outcome.stdout);
    errdefer allocator.free(stdout_copy);
    const stderr_copy = try allocator.dupe(u8, outcome.stderr);

    return .{
        .ok = outcome.ok,
        .llm_text = llm_text,
        .ui_payload = .{ .command_outcome = .{
            .title = title,
            .exit_code = outcome.exit_code,
            .stdout = stdout_copy,
            .stderr = stderr_copy,
            .command = command,
        } },
    };
}

fn writeOutputDigest(writer: anytype, bytes: []const u8) !void {
    const is_utf8 = std.unicode.utf8ValidateSlice(bytes);
    const head_end = if (is_utf8)
        utf8PrefixEnd(bytes, @min(bytes.len, process_preview_side_bytes))
    else
        @min(bytes.len, process_preview_side_bytes);
    const remaining = bytes[head_end..];
    const tail_budget = @min(remaining.len, process_preview_side_bytes);
    const tail_start = (if (is_utf8)
        utf8SuffixStart(remaining, remaining.len - tail_budget)
    else
        remaining.len - tail_budget) + head_end;
    const omitted = tail_start - head_end;

    try writer.writeAll("{\"complete\":");
    try writer.writeAll(if (omitted == 0) "true" else "false");
    try writer.writeAll(",\"encoding\":\"");
    try writer.writeAll(if (is_utf8) "utf8" else "base64");
    try writer.writeByte('"');
    try writer.writeAll(",\"total_bytes\":");
    try writer.print("{d}", .{bytes.len});
    try writer.writeAll(",\"omitted_bytes\":");
    try writer.print("{d}", .{omitted});
    try writer.writeAll(",\"head\":");
    try writePreviewString(writer, bytes[0..head_end], is_utf8);
    try writer.writeAll(",\"tail\":");
    try writePreviewString(writer, bytes[tail_start..], is_utf8);
    try writer.writeByte('}');
}

fn writePreviewString(writer: anytype, bytes: []const u8, is_utf8: bool) !void {
    if (is_utf8) return json_writer.writeString(writer, bytes);
    var encoded_buf: [std.base64.standard.Encoder.calcSize(process_preview_side_bytes)]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&encoded_buf, bytes);
    try json_writer.writeString(writer, encoded);
}

/// Return a prefix boundary that never splits a valid UTF-8 codepoint. Invalid
/// bytes are treated as one-byte units so arbitrary process output remains
/// deterministic and loss accounting stays exact.
pub fn utf8PrefixEnd(bytes: []const u8, maximum: usize) usize {
    var end = @min(bytes.len, maximum);
    while (end > 0 and end < bytes.len and (bytes[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

/// Return a suffix boundary that never starts inside a valid UTF-8 codepoint.
pub fn utf8SuffixStart(bytes: []const u8, minimum: usize) usize {
    var start = @min(bytes.len, minimum);
    while (start < bytes.len and (bytes[start] & 0xc0) == 0x80) : (start += 1) {}
    return start;
}

/// Largest page a replayable read tool requests by default. The rendered
/// envelope is measured against `max_projected_tool_result_bytes` and the page
/// is shrunk when it overflows, so this is a request ceiling rather than a
/// worst-case escaping bound. A page an order of magnitude below the cap would
/// keep a handler unreadable inside one turn's tool-call budget.
pub const max_text_page_bytes: usize = 6 * 1024;

pub const TextPage = struct {
    offset: usize,
    end: usize,
    total_bytes: usize,
    content: []const u8,

    /// True when this page reaches the end of the content, which is the
    /// termination condition the read tools publish ("continue with next_offset
    /// until complete"). It is exactly `nextOffset() == null`; a caller that
    /// needs the whole content in one page must also require `offset == 0`.
    pub fn complete(self: TextPage) bool {
        return self.end == self.total_bytes;
    }

    pub fn nextOffset(self: TextPage) ?usize {
        return if (self.end < self.total_bytes) self.end else null;
    }
};

/// Select one exact, valid UTF-8 page. Callers own the surrounding envelope;
/// this helper centralizes cursor validation and codepoint-safe boundaries.
/// Render the largest page at `offset` whose complete envelope fits, halving
/// the byte budget on each refusal. Shared so the tools that page text cannot
/// diverge on the halving policy. `renderWithin(context, budget)` must return
/// `error.ToolContextProjectionTooLarge` when its envelope does not fit.
pub fn renderShrinkingPage(
    source: []const u8,
    offset: usize,
    max_bytes: usize,
    context: anytype,
    comptime renderWithin: anytype,
) !registry_mod.ToolResult {
    var budget = max_bytes;
    while (true) {
        const result = renderWithin(context, budget) catch |err| switch (err) {
            error.ToolContextProjectionTooLarge => {
                const page = try textPage(source, offset, budget);
                if (page.content.len <= 1) return err;
                budget = page.content.len / 2;
                continue;
            },
            else => return err,
        };
        return result;
    }
}

pub fn textPage(bytes: []const u8, offset: usize, maximum: usize) !TextPage {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8Text;
    if (offset > bytes.len or (offset < bytes.len and (bytes[offset] & 0xc0) == 0x80)) {
        return error.InvalidTextOffset;
    }
    const end = offset + utf8PrefixEnd(bytes[offset..], @min(maximum, bytes.len - offset));
    return .{
        .offset = offset,
        .end = end,
        .total_bytes = bytes.len,
        .content = bytes[offset..end],
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const IsolatedTmp = @import("../test_support/tmp.zig").IsolatedTmp;

test "hole publisher source cap leaves a fillable proposed-content boundary" {
    try testing.expect(holeReplacementFitsOutput(max_hole_handler_source_bytes, min_hole_expression_bytes));
    try testing.expect(!holeReplacementFitsOutput(max_hole_handler_source_bytes, min_hole_expression_bytes + 1));
    try testing.expect(!holeReplacementFitsOutput(max_hole_serialized_content_bytes, 0));
}

test "process result uses a bounded UTF-8-safe digest and preserves full UI output" {
    var stdout = std.ArrayList(u8).empty;
    defer stdout.deinit(testing.allocator);
    for (0..2000) |_| try stdout.appendSlice(testing.allocator, "blåbær");

    const outcome: CommandOutcome = .{
        .ok = false,
        .exit_code = 2,
        .term = "exited",
        .stdout = stdout.items,
        .stderr = @constCast("diagnostic"),
    };
    const argv = [_][]const u8{ "zig", "build", "test" };
    var result = try commandOutcomeToToolResult(testing.allocator, &argv, &outcome);
    defer result.deinit(testing.allocator);

    try testing.expect(result.llm_text.len <= max_projected_tool_result_bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.llm_text, .{});
    defer parsed.deinit();
    const stdout_digest = parsed.value.object.get("stdout").?.object;
    try testing.expect(!stdout_digest.get("complete").?.bool);
    try testing.expect(stdout_digest.get("omitted_bytes").?.integer > 0);
    try testing.expectEqual(@as(i64, @intCast(stdout.items.len)), stdout_digest.get("total_bytes").?.integer);
    // The digest accounts for every byte: head, tail, and the omitted middle.
    const head = stdout_digest.get("head").?.string;
    const tail = stdout_digest.get("tail").?.string;
    try testing.expect(std.mem.startsWith(u8, stdout.items, head));
    try testing.expect(std.mem.endsWith(u8, stdout.items, tail));
    try testing.expectEqual(
        @as(i64, @intCast(stdout.items.len - head.len - tail.len)),
        stdout_digest.get("omitted_bytes").?.integer,
    );

    switch (result.ui_payload.?) {
        .command_outcome => |payload| try testing.expectEqualStrings(stdout.items, payload.stdout),
        else => return error.TestUnexpectedResult,
    }
}

test "UTF-8 preview boundaries never split a codepoint" {
    const source = "abblåbærcd";
    const prefix_end = utf8PrefixEnd(source, 5);
    const suffix_start = utf8SuffixStart(source, 5);
    try testing.expect(std.unicode.utf8ValidateSlice(source[0..prefix_end]));
    try testing.expect(std.unicode.utf8ValidateSlice(source[suffix_start..]));
}

test "process digest base64-encodes non-UTF-8 output" {
    const invalid = [_]u8{ 0xff, 0x00, 0xfe };
    var out = registry_mod.helpers.TextBuffer.init(testing.allocator);
    defer out.deinit();
    try writeOutputDigest(out.writer(), &invalid);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("base64", parsed.value.object.get("encoding").?.string);
    try testing.expectEqualStrings("/wD+", parsed.value.object.get("head").?.string);
}

test "textPage rejects invalid UTF-8 and a mid-codepoint cursor" {
    const invalid = [_]u8{ 0xff, 0xfe };
    try testing.expectError(error.InvalidUtf8Text, textPage(&invalid, 0, 1));
    try testing.expectError(error.InvalidTextOffset, textPage("blåbær", 3, 2));
}

fn createSymlinkAbsolute(
    allocator: std.mem.Allocator,
    target_path: []const u8,
    link_path: []const u8,
    flags: std.Io.Dir.SymLinkFlags,
) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    try std.Io.Dir.symLinkAbsolute(io_backend.io(), target_path, link_path, flags);
}

test "isPathInsideRoot: exact match is inside" {
    try testing.expect(isPathInsideRoot("/a/b", "/a/b"));
}

test "isPathInsideRoot: strict child is inside" {
    try testing.expect(isPathInsideRoot("/a/b", "/a/b/c"));
    try testing.expect(isPathInsideRoot("/a/b", "/a/b/c/d.txt"));
}

test "isPathInsideRoot: prefix-only collision is rejected" {
    // `/a/bar` must not be considered inside `/a/b`; startsWith alone
    // would wrongly accept it. The separator check at root.len guards this.
    try testing.expect(!isPathInsideRoot("/a/b", "/a/bar"));
    try testing.expect(!isPathInsideRoot("/a/b", "/a/bc"));
}

test "isPathInsideRoot: unrelated path is outside" {
    try testing.expect(!isPathInsideRoot("/a/b", "/c/d"));
    try testing.expect(!isPathInsideRoot("/a/b", "/"));
}

test "resolveInsideWorkspace: plain relative path resolves inside" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-plain");
    defer tmp.cleanup(allocator);
    const root_real = try realPathAlloc(allocator, tmp.abs_path);
    defer allocator.free(root_real);
    const expected = try std.fs.path.resolve(allocator, &.{ root_real, "handler.ts" });
    defer allocator.free(expected);

    const resolved = try resolveInsideWorkspace(allocator, tmp.abs_path, "handler.ts");
    defer allocator.free(resolved);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveInsideWorkspace: refuses a secret path, also through a symlink" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-secret");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, ".env.prod.ts", "const k: string = \"secret\";\n");
    const target = try tmp.childPath(allocator, ".env.prod.ts");
    defer allocator.free(target);
    const link = try tmp.childPath(allocator, "notes.ts");
    defer allocator.free(link);
    try createSymlinkAbsolute(allocator, target, link, .{});

    try testing.expectError(error.SecretPath, resolveInsideWorkspace(allocator, tmp.abs_path, ".env.prod.ts"));
    try testing.expectError(error.SecretPath, resolveInsideWorkspace(allocator, tmp.abs_path, "config/.env.d/prod.txt"));
    try testing.expectError(error.SecretPath, resolveInsideWorkspace(allocator, tmp.abs_path, "notes.ts"));
    const plain = try resolveInsideWorkspace(allocator, tmp.abs_path, "src/handler.ts");
    allocator.free(plain);
}

test "resolveInsideWorkspace: rejects ../ escape" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-dotdot");
    defer tmp.cleanup(allocator);

    try testing.expectError(
        error.PathOutsideWorkspace,
        resolveInsideWorkspace(allocator, tmp.abs_path, "../etc/passwd"),
    );
}

test "resolveInsideWorkspace: rejects absolute path outside root" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-absolute-out");
    defer tmp.cleanup(allocator);

    try testing.expectError(
        error.PathOutsideWorkspace,
        resolveInsideWorkspace(allocator, tmp.abs_path, "/etc/passwd"),
    );
}

test "resolveInsideWorkspace: accepts absolute path inside root" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-absolute-in");
    defer tmp.cleanup(allocator);
    const root_real = try realPathAlloc(allocator, tmp.abs_path);
    defer allocator.free(root_real);
    const requested = try tmp.childPath(allocator, "deep/handler.ts");
    defer allocator.free(requested);
    const expected = try std.fs.path.resolve(allocator, &.{ root_real, "deep/handler.ts" });
    defer allocator.free(expected);

    const resolved = try resolveInsideWorkspace(allocator, tmp.abs_path, requested);
    defer allocator.free(resolved);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveInsideWorkspace: collapses redundant path segments within root" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-redundant");
    defer tmp.cleanup(allocator);
    const root_real = try realPathAlloc(allocator, tmp.abs_path);
    defer allocator.free(root_real);
    const expected = try std.fs.path.resolve(allocator, &.{ root_real, "handler.ts" });
    defer allocator.free(expected);

    const resolved = try resolveInsideWorkspace(allocator, tmp.abs_path, "sub/../handler.ts");
    defer allocator.free(resolved);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveInsideWorkspace: accepts symlink when final target stays inside root" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-symlink-in");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, "target.txt", "ok");
    const target = try tmp.childPath(allocator, "target.txt");
    defer allocator.free(target);
    const link = try tmp.childPath(allocator, "link-in");
    defer allocator.free(link);
    try createSymlinkAbsolute(allocator, target, link, .{});
    const target_real = try realPathAlloc(allocator, target);
    defer allocator.free(target_real);

    const resolved = try resolveInsideWorkspace(allocator, tmp.abs_path, "link-in");
    defer allocator.free(resolved);
    try testing.expectEqualStrings(target_real, resolved);
}

test "resolveInsideWorkspace: rejects symlink when final target leaves root" {
    const allocator = testing.allocator;
    var workspace = try IsolatedTmp.init(allocator, "resolve-inside-symlink-out-root");
    defer workspace.cleanup(allocator);
    var outside = try IsolatedTmp.init(allocator, "resolve-inside-symlink-out-target");
    defer outside.cleanup(allocator);
    try outside.writeFile(allocator, "secret.txt", "secret");
    const target = try outside.childPath(allocator, "secret.txt");
    defer allocator.free(target);
    const link = try workspace.childPath(allocator, "link-out");
    defer allocator.free(link);
    try createSymlinkAbsolute(allocator, target, link, .{});

    try testing.expectError(
        error.PathOutsideWorkspace,
        resolveInsideWorkspace(allocator, workspace.abs_path, "link-out"),
    );
}

test "resolveInsideWorkspace: new file under inside symlinked directory resolves to target directory" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "resolve-inside-symlink-dir");
    defer tmp.cleanup(allocator);
    try tmp.mkdir(allocator, "real-dir");
    const real_dir = try tmp.childPath(allocator, "real-dir");
    defer allocator.free(real_dir);
    const link_dir = try tmp.childPath(allocator, "link-dir");
    defer allocator.free(link_dir);
    try createSymlinkAbsolute(allocator, real_dir, link_dir, .{ .is_directory = true });
    const real_dir_canonical = try realPathAlloc(allocator, real_dir);
    defer allocator.free(real_dir_canonical);
    const expected = try std.fs.path.resolve(allocator, &.{ real_dir_canonical, "new.txt" });
    defer allocator.free(expected);

    const resolved = try resolveInsideWorkspace(allocator, tmp.abs_path, "link-dir/new.txt");
    defer allocator.free(resolved);
    try testing.expectEqualStrings(expected, resolved);
}

test "resolveInsideWorkspace: write through outside symlink is rejected before write" {
    const allocator = testing.allocator;
    var workspace = try IsolatedTmp.init(allocator, "resolve-inside-write-out-root");
    defer workspace.cleanup(allocator);
    var outside = try IsolatedTmp.init(allocator, "resolve-inside-write-out-target");
    defer outside.cleanup(allocator);
    try outside.writeFile(allocator, "secret.txt", "before");
    const target = try outside.childPath(allocator, "secret.txt");
    defer allocator.free(target);
    const link = try workspace.childPath(allocator, "link-out");
    defer allocator.free(link);
    try createSymlinkAbsolute(allocator, target, link, .{});

    try testing.expectError(
        error.PathOutsideWorkspace,
        resolveInsideWorkspace(allocator, workspace.abs_path, "link-out"),
    );

    const content = try @import("zts").file_io.readFile(allocator, target, 1024);
    defer allocator.free(content);
    try testing.expectEqualStrings("before", content);
}

test "relativeToRoot: self is rendered as '.'" {
    try testing.expectEqualStrings(".", relativeToRoot("/tmp/ws", "/tmp/ws"));
}

test "relativeToRoot: strips the root prefix and separator" {
    try testing.expectEqualStrings("handler.ts", relativeToRoot("/tmp/ws", "/tmp/ws/handler.ts"));
    try testing.expectEqualStrings("sub/handler.ts", relativeToRoot("/tmp/ws", "/tmp/ws/sub/handler.ts"));
}

test "workspaceRoot: returns an absolute cwd path" {
    const allocator = testing.allocator;
    const root = try workspaceRoot(allocator);
    defer allocator.free(root);
    try testing.expect(root.len > 0);
    try testing.expect(std.fs.path.isAbsolute(root));
}

test "resolveBinaryPath resolves a bare command name to an absolute path" {
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    // `sh` lives in /bin, which is on PATH and in default_search_path.
    const resolved = try resolveBinaryPath(testing.allocator, io_backend.io(), "sh");
    defer if (resolved) |r| testing.allocator.free(r);
    try testing.expect(resolved != null);
    try testing.expect(std.fs.path.isAbsolute(resolved.?));
    try testing.expect(std.mem.endsWith(u8, resolved.?, "/sh"));
}

test "resolveBinaryPath returns null when the name already contains a slash" {
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    try testing.expect((try resolveBinaryPath(testing.allocator, io_backend.io(), "./foo")) == null);
    try testing.expect((try resolveBinaryPath(testing.allocator, io_backend.io(), "/usr/bin/env")) == null);
}

test "resolveBinaryPath returns null for a name not on PATH" {
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    try testing.expect((try resolveBinaryPath(testing.allocator, io_backend.io(), "definitely_not_a_real_binary_zzqx")) == null);
}

test "tool preparation refuses a virtual path and an unmapped extension" {
    const allocator = std.testing.allocator;
    const typed = "const { value }: { value: any } = input;";
    try std.testing.expectError(error.UnsupportedAnyType, admitToolSource(allocator, typed, "handler.ts"));
    try std.testing.expectError(error.UnsupportedSourceExtension, admitToolSource(allocator, typed, "<eval>"));
    try std.testing.expectError(error.UnsupportedSourceExtension, admitToolSource(allocator, typed, "handler.js"));
    try admitToolSource(allocator, "const broken = ;", "handler.ts");
}

const Triple = struct {
    code: []const u8,
    line: u64,
    column: u64,

    fn lessThan(_: void, a: Triple, b: Triple) bool {
        const order = std.mem.order(u8, a.code, b.code);
        if (order != .eq) return order == .lt;
        if (a.line != b.line) return a.line < b.line;
        return a.column < b.column;
    }

    fn eql(a: Triple, b: Triple) bool {
        return std.mem.eql(u8, a.code, b.code) and a.line == b.line and a.column == b.column;
    }
};

fn triplesEqual(a: []const Triple, b: []const Triple) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!Triple.eql(x, y)) return false;
    return true;
}

fn writeTriples(w: *std.Io.Writer, triples: []const Triple) !void {
    try w.writeByte('[');
    for (triples, 0..) |t, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{s}@{d}:{d}", .{ t.code, t.line, t.column });
    }
    try w.writeByte(']');
}

/// True when the registry lists `code` under `source`.
pub fn isCodeFrom(source: zts.DiagnosticProjection.Source, code: []const u8) bool {
    for (zts.DiagnosticProjection.allCodes()) |entry| {
        if (entry.source == source and std.mem.eql(u8, entry.code, code)) return true;
    }
    return false;
}

/// The tool's diagnostics as sorted triples, or null when the result is a tool
/// error that holds no JSON envelope.
fn toolTriples(arena: std.mem.Allocator, llm_text: []const u8) !?[]Triple {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, llm_text, .{}) catch return null;
    if (parsed != .object) return null;
    const list = parsed.object.get("diagnostics") orelse return null;
    if (list != .array) return null;
    var out: std.ArrayList(Triple) = .empty;
    for (list.array.items) |item| {
        try out.append(arena, .{
            .code = item.object.get("code").?.string,
            .line = @intCast(item.object.get("line").?.integer),
            .column = @intCast(item.object.get("column").?.integer),
        });
    }
    std.mem.sort(Triple, out.items, {}, Triple.lessThan);
    return out.items;
}

/// One plan in the tool envelope: its kind, the position its edit targets,
/// and the ids it closes.
const PlanRef = struct {
    kind: []const u8,
    line: i64,
    column: i64,
    closes: []const std.json.Value,

    fn closesId(self: PlanRef, id: []const u8) bool {
        for (self.closes) |c| if (c == .string and std.mem.eql(u8, c.string, id)) return true;
        return false;
    }
};

/// The tool envelope parts the census checks: its verdict, its plans, and the
/// ids of the error diagnostics it reports.
const ToolEnvelope = struct {
    ok: ?bool,
    plans: []PlanRef,
    error_ids: [][]const u8,
};

fn toolEnvelope(arena: std.mem.Allocator, llm_text: []const u8) !ToolEnvelope {
    const empty: ToolEnvelope = .{ .ok = null, .plans = &.{}, .error_ids = &.{} };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, llm_text, .{}) catch return empty;
    if (parsed != .object) return empty;
    var plans: std.ArrayList(PlanRef) = .empty;
    if (parsed.object.get("plans")) |list| {
        for (list.array.items) |item| {
            const intent = item.object.get("edit_intent").?.object;
            try plans.append(arena, .{
                .kind = item.object.get("kind").?.string,
                .line = intent.get("line").?.integer,
                .column = intent.get("column").?.integer,
                .closes = item.object.get("closes").?.array.items,
            });
        }
    }
    var error_ids: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("diagnostics")) |list| {
        for (list.array.items) |item| {
            if (!std.mem.eql(u8, item.object.get("severity").?.string, "error")) continue;
            try error_ids.append(arena, item.object.get("id").?.string);
        }
    }
    const ok: ?bool = if (parsed.object.get("ok")) |v| (if (v == .bool) v.bool else null) else null;
    return .{ .ok = ok, .plans = plans.items, .error_ids = error_ids.items };
}

test "R7c census: tool diagnostics equal production over tests/corpus" {
    const pi_repair_plan = @import("pi_repair_plan.zig");
    const pi_goal_check = @import("pi_goal_check.zig");
    const property_goals = @import("../property_goals.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var io_backend = std.Io.Threaded.init(arena, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    const corpus_root = "tests/corpus";
    var cases: std.ArrayList([]const u8) = .empty;
    {
        var dir = try std.Io.Dir.cwd().openDir(io, corpus_root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".ts")) continue;
            try cases.append(arena, try std.fs.path.join(arena, &.{ corpus_root, entry.path }));
        }
    }
    std.mem.sort([]const u8, cases.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    const floor: usize = 282;
    if (cases.items.len < floor) {
        std.debug.print("R7c census: found {d} corpus cases, the floor is {d}\n", .{ cases.items.len, floor });
        return error.CorpusBelowFloor;
    }

    var compared: usize = 0;
    var with_diagnostics: usize = 0;
    var refused: usize = 0;
    var differences: std.ArrayList(u8) = .empty;
    var diff_count: usize = 0;
    // Every error the check reports, flow errors included, needs a plan at its position.
    var unplanned: std.ArrayList(u8) = .empty;
    var unplanned_count: usize = 0;
    var tier_result: usize = 0;
    var tier_intent: usize = 0;
    var tier_help: usize = 0;
    var tier_other: usize = 0;
    var error_codes: std.StringHashMapUnmanaged(void) = .empty;
    var helpless: std.ArrayList(u8) = .empty;
    var helpless_count: usize = 0;
    var wrong_verdict: std.ArrayList(u8) = .empty;
    var wrong_verdict_count: usize = 0;

    for (cases.items) |path| {
        const source = try zts.file_io.readFile(arena, path, 4 * 1024 * 1024);

        var check = try runProductionCheck(arena, source, path, null);
        defer check.deinit(arena);
        if (hasNoHandler(&check)) {
            refused += 1;
            continue;
        }
        const tool = try pi_repair_plan.planFromSource(arena, source, path, &.{});
        const tool_triples = (try toolTriples(arena, tool.llm_text)) orelse {
            refused += 1;
            continue;
        };

        var expected: std.ArrayList(Triple) = .empty;
        for (check.json_diagnostics.items) |diag| {
            if (isCodeFrom(.flow, diag.code)) continue;
            try expected.append(arena, .{ .code = diag.code, .line = diag.line, .column = diag.column });
        }
        std.mem.sort(Triple, expected.items, {}, Triple.lessThan);

        compared += 1;
        const envelope = try toolEnvelope(arena, tool.llm_text);
        const plans = envelope.plans;
        for (plans) |plan| {
            if (std.mem.eql(u8, plan.kind, "check_result_before_value")) tier_result += 1 else if (std.mem.eql(u8, plan.kind, "apply_repair_intent")) tier_intent += 1 else if (std.mem.eql(u8, plan.kind, "follow_diagnostic_help")) tier_help += 1 else tier_other += 1;
        }
        // A reported error is planned when a plan closes its id, so one plan
        // cannot stand for two errors that share a position.
        for (envelope.error_ids) |id| {
            const planned = for (plans) |plan| {
                if (plan.closesId(id)) break true;
            } else false;
            if (planned) continue;
            unplanned_count += 1;
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.print("{s}: {s} has no plan that closes it\n", .{ path, id });
            try unplanned.appendSlice(arena, aw.written());
        }
        for (check.json_diagnostics.items) |diag| {
            if (!std.mem.eql(u8, diag.severity, "error")) continue;
            try error_codes.put(arena, diag.code, {});
            // Every error carries help text (R8).
            const help = diag.suggestion orelse "";
            if (help.len == 0) {
                helpless_count += 1;
                var aw: std.Io.Writer.Allocating = .init(arena);
                try aw.writer.print("{s}: {s}@{d}:{d} has no help text\n", .{ path, diag.code, diag.line, diag.column });
                try helpless.appendSlice(arena, aw.written());
            }
            // A flow error is a witness, not a reported diagnostic: its plan
            // targets the error's position.
            if (!isCodeFrom(.flow, diag.code)) continue;
            const planned = for (plans) |plan| {
                if (plan.line == diag.line and plan.column == diag.column) break true;
            } else false;
            if (planned) continue;
            unplanned_count += 1;
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.print("{s}: {s}@{d}:{d} has no plan\n", .{ path, diag.code, diag.line, diag.column });
            try unplanned.appendSlice(arena, aw.written());
        }
        // The verdict answers the requested goals (owner Decision 4(a)): it is
        // false when the verifier did not run, a verifier or flow error remains,
        // or a goal is unproven, in the tool result and in its JSON alike.
        var goal_failure = !check.verify_ran;
        for (check.json_diagnostics.items) |diag| {
            if (!std.mem.eql(u8, diag.severity, "error")) continue;
            if (isCodeFrom(.verifier, diag.code) or isCodeFrom(.flow, diag.code)) goal_failure = true;
        }
        const unproven = try pi_goal_check.unprovenFromCheck(arena, &check, &property_goals.supported_goals);
        if (unproven.len > 0) goal_failure = true;
        const expected_ok = !goal_failure;
        if (tool.ok != expected_ok or envelope.ok != expected_ok) {
            wrong_verdict_count += 1;
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.print("{s}: the requested goals give ok={} but the tool reports ok={}\n", .{ path, expected_ok, tool.ok });
            try wrong_verdict.appendSlice(arena, aw.written());
        }

        if (expected.items.len > 0) with_diagnostics += 1;
        if (triplesEqual(tool_triples, expected.items)) continue;
        diff_count += 1;
        var aw: std.Io.Writer.Allocating = .init(arena);
        try aw.writer.print("{s}\n  tool: ", .{path});
        try writeTriples(&aw.writer, tool_triples);
        try aw.writer.writeAll("\n  production: ");
        try writeTriples(&aw.writer, expected.items);
        try aw.writer.writeByte('\n');
        try differences.appendSlice(arena, aw.written());
    }

    std.debug.print(
        "R7c census: cases={d} compared={d} with_diagnostics={d} refused_before_analysis={d} differences={d}\n",
        .{ cases.items.len, compared, with_diagnostics, refused, diff_count },
    );
    std.debug.print(
        "R7c census: error_codes={d} unplanned={d} helpless={d} wrong_verdict={d} plans: result={d} intent={d} help={d} other={d}\n",
        .{ error_codes.count(), unplanned_count, helpless_count, wrong_verdict_count, tier_result, tier_intent, tier_help, tier_other },
    );
    if (unplanned_count != 0) {
        std.debug.print("{s}", .{unplanned.items});
        return error.CensusUnplannedError;
    }
    if (helpless_count != 0) {
        std.debug.print("{s}", .{helpless.items});
        return error.CensusErrorWithoutHelp;
    }
    if (wrong_verdict_count != 0) {
        std.debug.print("{s}", .{wrong_verdict.items});
        return error.CensusWrongVerdict;
    }
    if (diff_count != 0) {
        std.debug.print("{s}", .{differences.items});
        return error.CensusDifference;
    }
    // Every case reaches the comparison. The diagnostic floor prevents an empty comparison.
    // A corpus change moves these counts.
    try testing.expectEqual(cases.items.len, compared);
    try testing.expectEqual(@as(usize, 223), with_diagnostics);
    // Every error carries a plan, and the tiers show where plans come from.
    try testing.expectEqual(@as(usize, 110), error_codes.count());
    try testing.expectEqual(@as(usize, 1), tier_result);
    try testing.expectEqual(@as(usize, 16), tier_intent);
    try testing.expectEqual(@as(usize, 220), tier_help);
    try testing.expectEqual(@as(usize, 18), tier_other);
}

test "runProductionCheck sees the project requiredProperties refusal" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "production-check-required");
    defer tmp.cleanup(allocator);
    try required_project.write(allocator, &tmp);
    const saved_cwd = try cwdPathAlloc(allocator);
    defer allocator.free(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);
    defer std.Io.Threaded.chdir(saved_cwd) catch {};

    const source = try zts.file_io.readFile(allocator, "src/handler.ts", default_output_limit);
    defer allocator.free(source);
    var check = try runProductionCheck(allocator, source, "src/handler.ts", null);
    defer check.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), check.json_diagnostics.items.len);
    try testing.expectEqualStrings("ZTS000", check.json_diagnostics.items[0].code);
    try testing.expectEqualStrings(required_project.refusal, check.json_diagnostics.items[0].message);
}

const required_project = @import("../test_support/required_properties_project.zig");
const cwdPathAlloc = @import("../test_support/cwd.zig").cwdPathAlloc;
