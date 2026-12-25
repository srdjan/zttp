//! `zttp init` — scaffold a new project or partner extension. This module
//! owns all scaffolding: the project templates, the extension templates, and
//! the file writers. Dispatch and error-to-exit-code translation stay in
//! dev_cli.main.

const std = @import("std");
const writeAllFd = @import("posix_util.zig").writeAllFd;

const zts = @import("zts");
const shared = @import("cli_shared.zig");
const cli_templates = @import("cli_templates.zig");
const Template = cli_templates.Template;
const parseTemplate = cli_templates.parseTemplate;

/// What `initCommand` decided after scaffolding. `enter_expert` asks the
/// dispatcher to chdir into the new project and launch `zttp expert` (the
/// `--expert` flag); `project_name` borrows from argv.
pub const InitOutcome = struct {
    enter_expert: bool = false,
    project_name: ?[]const u8 = null,
};

/// Parsed `zttp init` arguments, before any scaffolding side effect. Shared by
/// `initCommand` (which scaffolds) and `willEnterExpert` (which only inspects the
/// decision) so the two can never diverge on what `--expert` means.
const ParsedInitArgs = struct {
    template_name: []const u8 = "basic",
    project_name: ?[]const u8 = null,
    extension_name: ?[]const u8 = null,
    enter_expert: bool = false,
};

fn parseInitArgs(argv: []const []const u8) !ParsedInitArgs {
    if (argv.len == 0) return error.MissingProjectName;

    var parsed: ParsedInitArgs = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        }
        if (std.mem.eql(u8, arg, "--template")) {
            parsed.template_name = try shared.takeArg(&i, argv, error.MissingTemplate);
            continue;
        }
        if (std.mem.eql(u8, arg, "--extension")) {
            parsed.extension_name = try shared.takeArg(&i, argv, error.MissingExtensionName);
            continue;
        }
        if (std.mem.eql(u8, arg, "--expert")) {
            parsed.enter_expert = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        }
        if (parsed.project_name == null) {
            parsed.project_name = arg;
            continue;
        }
        return error.InvalidArgument;
    }
    return parsed;
}

/// Whether `zttp init <argv>` would launch the expert agent after scaffolding.
/// The dispatcher uses this to run the model-backend check before scaffolding,
/// without re-deriving `--expert` from a raw token scan: this honors `--help`
/// (returns false), ignores `--expert` when `--extension` wins or when
/// `--template` consumes `--expert` as its value, exactly as the real flow does.
pub fn willEnterExpert(argv: []const []const u8) bool {
    const parsed = parseInitArgs(argv) catch return false;
    return parsed.enter_expert and parsed.extension_name == null;
}

pub fn initCommand(allocator: std.mem.Allocator, argv: []const []const u8) !InitOutcome {
    const parsed = try parseInitArgs(argv);

    if (parsed.extension_name) |name| {
        try validateProjectName(name);
        try scaffoldExtension(allocator, name);
        printInitExtensionNextSteps(name);
        return .{};
    }

    const name = parsed.project_name orelse return error.MissingProjectName;
    try validateProjectName(name);
    const template = parseTemplate(parsed.template_name) orelse return error.InvalidTemplate;

    try scaffoldProject(allocator, name, template);
    if (parsed.enter_expert) {
        printInitExpertHandoff(name);
        return .{ .enter_expert = true, .project_name = name };
    }
    printInitNextSteps(name, template);
    return .{};
}

fn validateProjectName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidProjectName;
    if (std.fs.path.isAbsolute(name)) return error.InvalidProjectName;

    for (name, 0..) |c, i| {
        const is_letter = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
        const is_digit = c >= '0' and c <= '9';
        const is_separator = c == '-' or c == '_';

        if (i == 0 and !is_letter and !is_digit) return error.InvalidProjectName;
        if (!is_letter and !is_digit and !is_separator) return error.InvalidProjectName;
    }
}

fn scaffoldPaths(allocator: std.mem.Allocator, name: []const u8, relative_paths: []const []const u8) ![][]u8 {
    const paths = try allocator.alloc([]u8, relative_paths.len);
    errdefer allocator.free(paths);

    var initialized: usize = 0;
    errdefer for (paths[0..initialized]) |path| allocator.free(path);
    for (relative_paths, 0..) |relative_path, i| {
        paths[i] = try allocator.print("{s}/{s}", .{ name, relative_path });
        initialized += 1;
    }
    return paths;
}

fn freeScaffoldPaths(allocator: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

fn refuseExistingTargets(io: std.Io, paths: []const []const u8) !void {
    for (paths) |path| {
        std.Io.Dir.access(std.Io.Dir.cwd(), io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        reportScaffoldConflict(path);
        return error.ScaffoldTargetExists;
    }
}

fn createScaffoldDir(io: std.Io, path: []const u8) !bool {
    return try std.Io.Dir.cwd().createDirPathStatus(io, path, .default_dir) == .created;
}

fn rollbackScaffoldFiles(io: std.Io, paths: []const []const u8) void {
    var i = paths.len;
    while (i > 0) {
        i -= 1;
        std.Io.Dir.cwd().deleteFile(io, paths[i]) catch {};
    }
}

fn reportScaffoldConflict(path: []const u8) void {
    std.debug.print(
        "error: '{s}' already exists. Pick a different name or remove the conflicting file; zttp init will not overwrite it.\n",
        .{path},
    );
}

pub fn scaffoldProject(allocator: std.mem.Allocator, name: []const u8, template: Template) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    // Named init scaffolds refuse every existing target before writing.
    const relative_paths = [_][]const u8{
        "zttp.json",
        handlerPathForTemplate(template),
        "tests/handler.test.jsonl",
        ".gitignore",
        "README.md",
        "public/.keep",
        "AGENTS.md",
        "CLAUDE.md",
        ".claude/settings.json",
    };
    const paths = try scaffoldPaths(allocator, name, &relative_paths);
    defer freeScaffoldPaths(allocator, paths);
    try refuseExistingTargets(io, paths);

    const project_dir_created = try createScaffoldDir(io, name);
    errdefer if (project_dir_created) std.Io.Dir.cwd().deleteDir(io, name) catch {};
    const src_dir = try allocator.print("{s}/src", .{name});
    defer allocator.free(src_dir);
    const src_dir_created = try createScaffoldDir(io, src_dir);
    errdefer if (src_dir_created) std.Io.Dir.cwd().deleteDir(io, src_dir) catch {};
    const tests_dir = try allocator.print("{s}/tests", .{name});
    defer allocator.free(tests_dir);
    const tests_dir_created = try createScaffoldDir(io, tests_dir);
    errdefer if (tests_dir_created) std.Io.Dir.cwd().deleteDir(io, tests_dir) catch {};
    const public_dir = try allocator.print("{s}/public", .{name});
    defer allocator.free(public_dir);
    const public_dir_created = try createScaffoldDir(io, public_dir);
    errdefer if (public_dir_created) std.Io.Dir.cwd().deleteDir(io, public_dir) catch {};
    const claude_dir = try allocator.print("{s}/.claude", .{name});
    defer allocator.free(claude_dir);
    const claude_dir_created = try createScaffoldDir(io, claude_dir);
    errdefer if (claude_dir_created) std.Io.Dir.cwd().deleteDir(io, claude_dir) catch {};

    var files_written: usize = 0;
    errdefer rollbackScaffoldFiles(io, paths[0..files_written]);

    try writeProjectFile(allocator, paths[0], defaultManifest);
    files_written += 1;
    try writeProjectFile(allocator, paths[1], switch (template) {
        .basic => basicHandler,
        .api => apiHandler,
    });
    files_written += 1;
    try writeProjectFile(allocator, paths[2], switch (template) {
        .basic => basicTests,
        .api => apiTests,
    });
    files_written += 1;
    try writeProjectFile(allocator, paths[3], gitignoreSource);
    files_written += 1;
    try writeProjectFile(allocator, paths[4], switch (template) {
        .basic => basicReadme,
        .api => apiReadme,
    });
    files_written += 1;
    try writeProjectFile(allocator, paths[5], "");
    files_written += 1;
    try writeProjectFile(allocator, paths[6], agentInstructions);
    files_written += 1;
    try writeProjectFile(allocator, paths[7], claudeInstructions);
    files_written += 1;
    try writeProjectFile(allocator, paths[8], claudeSettings);
    files_written += 1;
}

fn scaffoldExtension(allocator: std.mem.Allocator, name: []const u8) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    const relative_paths = [_][]const u8{
        "zttp-module.json",
        "src/root.zig",
        "build.zig",
        "build.zig.zon",
        "handler.ts",
        "README.md",
        ".gitignore",
    };
    const paths = try scaffoldPaths(allocator, name, &relative_paths);
    defer freeScaffoldPaths(allocator, paths);
    try refuseExistingTargets(io, paths);

    const extension_dir_created = try createScaffoldDir(io, name);
    errdefer if (extension_dir_created) std.Io.Dir.cwd().deleteDir(io, name) catch {};
    const src_dir = try allocator.print("{s}/src", .{name});
    defer allocator.free(src_dir);
    const src_dir_created = try createScaffoldDir(io, src_dir);
    errdefer if (src_dir_created) std.Io.Dir.cwd().deleteDir(io, src_dir) catch {};

    var files_written: usize = 0;
    errdefer rollbackScaffoldFiles(io, paths[0..files_written]);

    const manifest = try renderExtensionTemplate(allocator, io, extension_manifest_template, name);
    defer allocator.free(manifest);
    try writeProjectFile(allocator, paths[0], manifest);
    files_written += 1;

    const root_zig = try renderExtensionTemplate(allocator, io, extension_root_zig_template, name);
    defer allocator.free(root_zig);
    try writeProjectFile(allocator, paths[1], root_zig);
    files_written += 1;

    const build_zig = try renderExtensionTemplate(allocator, io, extension_build_zig_template, name);
    defer allocator.free(build_zig);
    try writeProjectFile(allocator, paths[2], build_zig);
    files_written += 1;

    const build_zon = try renderExtensionTemplate(allocator, io, extension_build_zon_template, name);
    defer allocator.free(build_zon);
    try writeProjectFile(allocator, paths[3], build_zon);
    files_written += 1;

    const handler_ts = try renderExtensionTemplate(allocator, io, extension_handler_ts_template, name);
    defer allocator.free(handler_ts);
    try writeProjectFile(allocator, paths[4], handler_ts);
    files_written += 1;

    const readme = try renderExtensionTemplate(allocator, io, extension_readme_template, name);
    defer allocator.free(readme);
    try writeProjectFile(allocator, paths[5], readme);
    files_written += 1;

    try writeProjectFile(allocator, paths[6], gitignoreSource);
    files_written += 1;
}

/// Substitute the placeholder `{{name}}` with the supplied extension name.
/// Caller owns the returned slice.
fn renderExtensionTemplate(
    allocator: std.mem.Allocator,
    io: std.Io,
    template: []const u8,
    name: []const u8,
) ![]u8 {
    const package_name = try extensionPackageName(allocator, name);
    defer allocator.free(package_name);
    const fingerprint = extensionPackageFingerprint(io, package_name);
    const fingerprint_text = try allocator.print("0x{x}", .{fingerprint});
    defer allocator.free(fingerprint_text);

    const named = try std.mem.replaceOwned(u8, allocator, template, "{{name}}", name);
    defer allocator.free(named);
    const packaged = try std.mem.replaceOwned(u8, allocator, named, "{{package_name}}", package_name);
    defer allocator.free(packaged);
    return std.mem.replaceOwned(u8, allocator, packaged, "{{fingerprint}}", fingerprint_text);
}

fn extensionPackageName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const prefix = "zttp_ext_";
    const max_package_name_len = 32;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, prefix);
    for (name) |c| {
        try out.append(allocator, normalizeExtensionPackageChar(c));
    }
    if (out.items.len <= max_package_name_len) return out.toOwnedSlice(allocator);

    out.clearRetainingCapacity();
    try out.appendSlice(allocator, prefix);

    const suffix_len = 9; // "_" plus eight lowercase CRC32 hex digits.
    const base_budget = max_package_name_len - prefix.len - suffix_len;
    for (name[0..@min(name.len, base_budget)]) |c| {
        try out.append(allocator, normalizeExtensionPackageChar(c));
    }

    var checksum_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &checksum_bytes, std.hash.crc.@"CRC-32/ISO-HDLC".hash(name), .big);
    const checksum_hex = std.fmt.bytesToHex(checksum_bytes, .lower);
    try out.append(allocator, '_');
    try out.appendSlice(allocator, &checksum_hex);

    return out.toOwnedSlice(allocator);
}

fn normalizeExtensionPackageChar(c: u8) u8 {
    return switch (c) {
        '-' => '_',
        'A'...'Z' => std.ascii.toLower(c),
        else => c,
    };
}

fn extensionPackageFingerprint(io: std.Io, package_name: []const u8) u64 {
    var id: u32 = undefined;
    io.randomSecure(std.mem.asBytes(&id)) catch io.random(std.mem.asBytes(&id));
    id = 1 + (id % (std.math.maxInt(u32) - 1));
    const checksum = std.hash.crc.@"CRC-32/ISO-HDLC".hash(package_name);
    return (@as(u64, checksum) << 32) | id;
}

fn printInitExtensionNextSteps(name: []const u8) void {
    std.debug.print("Initialized zttp extension in {s}\n", .{name});
    std.debug.print("Next steps:\n", .{});
    std.debug.print("  cd {s}\n", .{name});
    std.debug.print("  # adjust build.zig.zon to point at the version of zttp-sdk you depend on,\n", .{});
    std.debug.print("  # then `zig build` to compile the native binding.\n", .{});
}

/// Print the post-init welcome panel. `zttp dev` owns the first-run tour so
/// the tour marker is written inside the project on the first real dev run.
fn printInitNextSteps(name: []const u8, template: Template) void {
    const tty = shared.stderrIsTty();
    const c = shared.palette(tty);

    std.debug.print("\n", .{});
    std.debug.print("  {s}+{s} initialized zttp project in {s}{s}{s}\n", .{ c.green, c.reset, c.bold, name, c.reset });
    std.debug.print("  template: {s}\n", .{@tagName(template)});
    std.debug.print("  {s}----------------------------------------------------------------------{s}\n", .{ c.dim, c.reset });
    std.debug.print("\n", .{});
    std.debug.print("  created:\n", .{});
    std.debug.print("    zttp.json\n", .{});
    std.debug.print("    {s}\n", .{handlerPathForTemplate(template)});
    std.debug.print("    tests/handler.test.jsonl\n", .{});
    std.debug.print("    public/.keep\n", .{});
    std.debug.print("    README.md\n", .{});
    std.debug.print("    .gitignore\n", .{});
    std.debug.print("    AGENTS.md, CLAUDE.md, .claude/settings.json\n", .{});
    std.debug.print("\n", .{});
    std.debug.print("  {s}edit your handler. watch the proof flip live.{s}\n", .{ c.bold, c.reset });
    std.debug.print("\n", .{});
    std.debug.print("  try it:\n", .{});
    std.debug.print("\n", .{});
    std.debug.print("    cd {s}\n", .{name});
    std.debug.print("    {s}zttp dev{s}          {s}# watch and prove on every save{s}\n", .{ c.cyan, c.reset, c.dim, c.reset });
    std.debug.print("    curl http://127.0.0.1:3000{s}\n", .{starterPathForTemplate(template)});
    std.debug.print("\n", .{});
    std.debug.print("    {s}zttp test{s}         {s}# run tests/handler.test.jsonl{s}\n", .{ c.cyan, c.reset, c.dim, c.reset });
    std.debug.print("    {s}zttp deploy{s}       {s}# build, prove, and deploy to .zttp/deploy/{s}{s}\n", .{ c.cyan, c.reset, c.dim, name, c.reset });
    std.debug.print("\n", .{});
}

/// `init --expert` scaffolds, then hands off to the expert agent. Keep this
/// short: the expert REPL paints its own banner right after.
fn printInitExpertHandoff(name: []const u8) void {
    const tty = shared.stderrIsTty();
    const c = shared.palette(tty);
    std.debug.print("\n", .{});
    std.debug.print("  {s}+{s} initialized zttp project in {s}{s}{s}\n", .{ c.green, c.reset, c.bold, name, c.reset });
    std.debug.print("  {s}entering expert mode - describe the handler you want{s}\n", .{ c.dim, c.reset });
    std.debug.print("\n", .{});
}

pub fn printInitHelp() !void {
    const help =
        \\zttp init <name> [--template basic|api] [--expert]
        \\zttp init --extension <name>
        \\
        \\Create a new zttp project or extension directory.
        \\With --expert, scaffold the project and then enter `zttp expert`
        \\(the interactive compiler-in-the-loop agent) inside it.
        \\Names may contain letters, numbers, '-' and '_', and must start with
        \\a letter or number.
        \\
        \\Project files (default):
        \\  zttp.json
        \\  src/handler.ts
        \\  tests/handler.test.jsonl
        \\  public/
        \\  .gitignore
        \\  README.md
        \\  AGENTS.md              instructions for a coding agent
        \\  CLAUDE.md              reads AGENTS.md
        \\  .claude/settings.json  runs `zttp check` after each edit by Claude Code
        \\
        \\Project templates:
        \\  basic   Proof-focused starter for the default dev loop
        \\  api     JSON health and echo endpoints
        \\
        \\Extension files (--extension):
        \\  zttp-module.json     proof metadata for the partner module
        \\  src/root.zig           native Zig binding against zttp-sdk
        \\  build.zig
        \\  build.zig.zon
        \\  handler.ts             sample handler importing zttp-ext:<name>
        \\  .gitignore
        \\  README.md
        \\
        \\Examples:
        \\  zttp init my-app
        \\  zttp init my-app --expert
        \\  zttp init --extension my-partner
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

fn handlerPathForTemplate(template: Template) []const u8 {
    return switch (template) {
        .basic, .api => "src/handler.ts",
    };
}

fn starterPathForTemplate(template: Template) []const u8 {
    return switch (template) {
        .api => "/health",
        .basic => "/",
    };
}

fn writeProjectFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    zts.file_io.writeFileCreateExclusive(allocator, path, data) catch |err| {
        if (err == error.PathAlreadyExists) {
            reportScaffoldConflict(path);
            return error.ScaffoldTargetExists;
        }
        return err;
    };
}

const defaultManifest =
    \\{
    \\  "entry": "src/handler.ts",
    \\  "port": 3000
    \\}
;

const basicHandler =
    \\// Starter handler with author-declared specs.
    \\// Run `zttp dev` to check every spec again on each save.
    \\
    \\
    \\type Guardrails<T> = Proof<T,
    \\    | "deterministic"
    \\    | "no_secret_leakage"
    \\    | "injection_safe"
    \\>;
    \\
    \\function handler(req: Request): Guardrails<Response> {
    \\    if (req.method === "GET" && req.path === "/") {
    \\        return Response.html(
    \\            "<main><h1>Hello, world!</h1><p>Proven at compile time.</p></main>"
    \\        );
    \\    }
    \\    return Response.json({ error: "not found" }, { status: 404 });
    \\}
;

const apiHandler =
    \\
    \\// Author-declared guardrails. Declaring an explicit Spec scopes the proof
    \\// to these properties; without it every supported spec is active, and the
    \\// /echo route below (which reflects the request body) cannot discharge
    \\// pii_contained. Run `zttp check` to see them proven at compile time.
    \\type Guardrails<T> = Proof<T,
    \\    | "deterministic"
    \\    | "no_secret_leakage"
    \\    | "injection_safe"
    \\>;
    \\
    \\function handler(req: Request): Guardrails<Response> {
    \\    if (req.method === "GET" && req.path === "/health") {
    \\        return Response.json({ ok: true });
    \\    }
    \\
    \\    if (req.method === "POST" && req.path === "/echo") {
    \\        return Response.json({
    \\            method: req.method,
    \\            body: req.body ?? ""
    \\        });
    \\    }
    \\
    \\    return Response.json({ error: "not found" }, { status: 404 });
    \\}
;

const basicTests =
    \\{"type":"test","name":"root renders greeting html"}
    \\{"type":"request","method":"GET","url":"/?probe=1","headers":{},"body":null}
    \\{"type":"expect","status":200,"bodyContains":"Hello,"}
;

const apiTests =
    \\{"type":"test","name":"health returns ok"}
    \\{"type":"request","method":"GET","url":"/health","headers":{},"body":null}
    \\{"type":"expect","status":200,"body":"{\"ok\":true}"}
;

const gitignoreSource =
    \\.zig-cache/
    \\zig-cache/
    \\zig-out/
    \\.zttp/
    \\.DS_Store
;

/// The rules that first drafts break most often. The checker reports the rest.
const agentInstructions =
    \\# Instructions for coding agents
    \\
    \\This project uses zttp. A handler is written in a restricted TypeScript
    \\profile, and `zttp check` decides what is correct.
    \\
    \\- After each edit of a `.ts` file, run `zttp check` and correct every error.
    \\  The task is complete only when it reports 0 errors. `zttp expert`
    \\  runs this check itself.
    \\- Add a test to `tests/handler.test.jsonl` for each new route, and run
    \\  `zttp test`.
    \\- Keep the `Proof<...>` type of the handler. Ask the user before you remove a
    \\  property.
    \\- These forms are refused: classes, `new`, `this`, `async`, `await`, `try`,
    \\  `while`, `switch`, destructuring, template interpolation, regular
    \\  expressions, `==`, `++`, and `+=`.
    \\- Build a string with `["Hello, ", String(name)].join("")`.
    \\- End each statement with a semicolon.
    \\- `zttp describe-rule <code>` explains an error. `zttp modules` lists the
    \\  imports.
    \\
;

const claudeInstructions = "@AGENTS.md\n";

/// Claude Code shows the output of this hook to the agent only on exit 2.
/// `zttp check` exits 0 when it is clean and 2 for warnings only. Every other
/// status, which includes a missing `zttp`, must reach the agent.
const claudeSettings =
    \\{
    \\  "hooks": {
    \\    "PostToolUse": [
    \\      {
    \\        "matcher": "Edit|Write",
    \\        "hooks": [
    \\          {
    \\            "type": "command",
    \\            "command": "cd \"$CLAUDE_PROJECT_DIR\" && zttp check >&2; case $? in 0|2) exit 0 ;; *) exit 2 ;; esac"
    \\          }
    \\        ]
    \\      }
    \\    ]
    \\  }
    \\}
    \\
;

const basicReadme =
    \\# zttp app
    \\
    \\## Quick start
    \\
    \\1. Start the terminal proof loop:
    \\
    \\       zttp dev
    \\
    \\2. Edit `src/handler.ts` in your editor. The HUD re-verifies on save and
    \\   shows the verdict, proven surface, proof deltas, and spec diagnostics.
    \\
    \\3. Run the fixture:
    \\
    \\       zttp test
    \\
    \\4. When you are happy with the verdict, do a verified local deploy. It
    \\   builds a self-contained binary and records the proof in the ledger at
    \\   `.zttp/proofs.jsonl`:
    \\
    \\       zttp deploy
    \\       ./.zttp/deploy/<this-app-name>
    \\
    \\## More
    \\
    \\- `AGENTS.md` - instructions for your coding agent. Claude Code also runs
    \\  `zttp check` after each edit
    \\- `zttp expert` - interactive compiler-in-the-loop agent
    \\- `zttp help --all` - advanced commands
;

const apiReadme =
    \\# zttp API app
    \\
    \\## Quick start
    \\
    \\1. Start the local dev loop:
    \\
    \\       zttp dev
    \\
    \\2. Try the starter endpoints:
    \\
    \\       curl http://127.0.0.1:3000/health
    \\       curl -X POST http://127.0.0.1:3000/echo -d 'hello'
    \\
    \\3. Run the fixture:
    \\
    \\       zttp test
    \\
    \\4. Deploy locally (builds the binary and records the proof ledger entry):
    \\
    \\       zttp deploy
    \\
    \\## More
    \\
    \\- `AGENTS.md` - instructions for your coding agent. Claude Code also runs
    \\  `zttp check` after each edit
    \\- `zttp expert` - interactive compiler-in-the-loop agent
    \\- `zttp help --all` - advanced commands
;

// `{{name}}` is replaced by the extension name at scaffold time.
const extension_manifest_template =
    \\{
    \\  "schemaVersion": 1,
    \\  "specifier": "zttp-ext:{{name}}",
    \\  "backend": "native-zig",
    \\  "stateModel": "none",
    \\  "requiredCapabilities": [],
    \\  "exports": [
    \\    {
    \\      "name": "greet",
    \\      "params": ["string"],
    \\      "returns": "string",
    \\      "effect": "read",
    \\      "traceable": true
    \\    }
    \\  ]
    \\}
    \\
;

const extension_root_zig_template =
    \\const sdk = @import("zttp-sdk");
    \\
    \\pub const binding = sdk.ModuleBinding{
    \\    .specifier = "zttp-ext:{{name}}",
    \\    .name = "ext_{{name}}",
    \\    .required_capabilities = &.{},
    \\    .exports = &.{
    \\        .{
    \\            .name = "greet",
    \\            .module_func = greetNative,
    \\            .arg_count = 1,
    \\            .effect = .read,
    \\            .returns = .string,
    \\            .param_types = &.{.string},
    \\            .traceable = true,
    \\        },
    \\    },
    \\};
    \\
    \\comptime {
    \\    sdk.validateBindings(&.{binding});
    \\}
    \\
    \\fn greetNative(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    \\    const subject = if (args.len > 0) sdk.extractString(args[0]) orelse "world" else "world";
    \\    const prefix = "hello, ";
    \\    var buf: [256]u8 = undefined;
    \\    const subject_len = @min(subject.len, buf.len - prefix.len);
    \\    @memcpy(buf[0..prefix.len], prefix);
    \\    @memcpy(buf[prefix.len..][0..subject_len], subject[0..subject_len]);
    \\    return sdk.createString(handle, buf[0 .. prefix.len + subject_len]);
    \\}
    \\
;

const extension_build_zig_template =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const sdk_dep = b.dependency("zttp_sdk", .{
    \\        .target = target,
    \\        .optimize = optimize,
    \\    });
    \\
    \\    _ = b.addModule("{{name}}", .{
    \\        .root_source_file = b.path("src/root.zig"),
    \\        .target = target,
    \\        .optimize = optimize,
    \\        .imports = &.{
    \\            .{ .name = "zttp-sdk", .module = sdk_dep.module("zttp-sdk") },
    \\        },
    \\    });
    \\}
    \\
;

const extension_build_zon_template =
    \\.{
    \\    .name = .{{package_name}},
    \\    .version = "0.0.0",
    \\    .fingerprint = {{fingerprint}}, // Changing this has security and trust implications.
    \\    .minimum_zig_version = "0.17.1",
    \\    .dependencies = .{
    \\        // Replace this placeholder with the version of zttp-sdk you depend on.
    \\        // For monorepo use, set `.path = "../zttp-sdk"`. For external use,
    \\        // run `zig fetch --save <url>` to pin a release tarball.
    \\        .zttp_sdk = .{
    \\            .path = "../zttp-sdk",
    \\        },
    \\    },
    \\    .paths = .{
    \\        "build.zig",
    \\        "build.zig.zon",
    \\        "src",
    \\        "zttp-module.json",
    \\    },
    \\}
    \\
;

const extension_handler_ts_template =
    \\import { greet } from "zttp-ext:{{name}}";
    \\
    \\function handler(req: Request): Response {
    \\    if (req.method === "GET" && req.path === "/") {
    \\        return Response.text(greet("zttp"));
    \\    }
    \\    return Response.text("Not Found", { status: 404 });
    \\}
    \\
;

const extension_readme_template =
    \\# zttp-ext:{{name}}
    \\
    \\A minimal zttp extension scaffolded by `zttp init --extension {{name}}`.
    \\
    \\## Files
    \\
    \\- `zttp-module.json` - proof metadata that the analyzer reads through
    \\  `--module-manifest`.
    \\- `src/root.zig` - the native Zig binding that implements the export.
    \\- `build.zig` / `build.zig.zon` - Zig build wiring against `zttp-sdk`.
    \\- `handler.ts` - a sibling handler that imports `zttp-ext:{{name}}` so
    \\  you can verify end-to-end with
    \\  `zts compile --module-manifest zttp-module.json handler.ts handler.zig`.
    \\
    \\## Wire up `zttp-sdk`
    \\
    \\`build.zig.zon` ships with a `path = "../zttp-sdk"` placeholder. For
    \\external use, swap it for a `zig fetch --save <url>` line that pins a
    \\released tarball. Then run `zig build` to compile the binding.
    \\The extension SDK and runtime bridge are revision-locked. Rebuild the
    \\extension whenever its target runtime changes. Handle-bound operations
    \\use distinct symbols so an incompatible call fails at link time.
    \\
;

test "initCommand validates arguments before writing files" {
    try std.testing.expectError(error.MissingProjectName, initCommand(std.testing.allocator, &.{}));
    try std.testing.expectError(error.HelpRequested, initCommand(std.testing.allocator, &.{"--help"}));
    try std.testing.expectError(error.MissingTemplate, initCommand(std.testing.allocator, &.{ "demo", "--template" }));
    try std.testing.expectError(error.InvalidTemplate, initCommand(std.testing.allocator, &.{ "demo", "--template", "react" }));
    try std.testing.expectError(error.UnknownOption, initCommand(std.testing.allocator, &.{ "demo", "--bad" }));
}

test "init into an existing target returns ScaffoldTargetExists" {
    const testing = std.testing;
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "demo");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "demo/README.md", "user readme\n");
    try testing.expectError(error.ScaffoldTargetExists, initCommand(testing.allocator, &.{"demo"}));

    try std.Io.Dir.cwd().createDirPath(io, "alpha");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "alpha/build.zig", "user build\n");
    try testing.expectError(error.ScaffoldTargetExists, initCommand(testing.allocator, &.{ "--extension", "alpha" }));
}

test "validateProjectName accepts simple safe names" {
    try validateProjectName("demo");
    try validateProjectName("demo-app");
    try validateProjectName("demo_app_1");
    try validateProjectName("123-demo");
}

test "validateProjectName rejects paths and shell-confusing names" {
    const invalid = [_][]const u8{
        "",
        ".",
        "..",
        "../demo",
        "demo/app",
        "demo\\app",
        "-demo",
        "_demo",
        "demo app",
        "demo.app",
    };
    for (invalid) |name| {
        try std.testing.expectError(error.InvalidProjectName, validateProjectName(name));
    }
}

test "init --extension scaffolds a manifest the parser accepts" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try scaffoldExtension(testing.allocator, "demoext");

    const expected = [_][]const u8{
        "demoext/zttp-module.json",
        "demoext/src/root.zig",
        "demoext/build.zig",
        "demoext/build.zig.zon",
        "demoext/handler.ts",
        "demoext/.gitignore",
        "demoext/README.md",
    };
    for (expected) |path| {
        try std.Io.Dir.access(std.Io.Dir.cwd(), testing.io, path, .{});
    }

    const manifest_bytes = try zts.file_io.readFile(testing.allocator, "demoext/zttp-module.json", 256 * 1024);
    defer testing.allocator.free(manifest_bytes);
    var manifest = try zts.ModuleMetadata.parse(testing.allocator, manifest_bytes);
    defer manifest.deinit(testing.allocator);
    try testing.expectEqualStrings("zttp-ext:demoext", manifest.specifier);
    try testing.expectEqual(@as(usize, 1), manifest.exports.items.len);
    try testing.expectEqualStrings("greet", manifest.exports.items[0].name);

    const readme = try zts.file_io.readFile(testing.allocator, "demoext/README.md", 256 * 1024);
    defer testing.allocator.free(readme);
    try testing.expect(std.mem.find(u8, readme, "SDK and runtime bridge are revision-locked") != null);
}

test "init --extension sanitizes build zon package name for hyphenated names" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try scaffoldExtension(testing.allocator, "demo-ext");

    const build_zon = try zts.file_io.readFile(testing.allocator, "demo-ext/build.zig.zon", 256 * 1024);
    defer testing.allocator.free(build_zon);
    try testing.expect(std.mem.find(u8, build_zon, ".name = .zttp_ext_demo_ext") != null);
    try testing.expect(std.mem.find(u8, build_zon, ".fingerprint = 0x") != null);
}

test "init --extension package fingerprint uses package name checksum" {
    const testing = std.testing;
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    const package_name = try extensionPackageName(testing.allocator, "Demo-Ext");
    defer testing.allocator.free(package_name);

    try testing.expectEqualStrings("zttp_ext_demo_ext", package_name);
    const fingerprint = extensionPackageFingerprint(io, package_name);
    try testing.expectEqual(std.hash.crc.@"CRC-32/ISO-HDLC".hash(package_name), @as(u32, @truncate(fingerprint >> 32)));
    // Zig rejects fingerprint ids 0 and 0xffffffff (checked against the 0.16.0 compiler).
    const id: u32 = @truncate(fingerprint);
    try testing.expect(id != 0 and id != 0xffffffff);
}

test "init --extension package name stays within Zig manifest limit" {
    const testing = std.testing;
    const name = "Very-Long-Extension-Name-That-Still-Scaffolds";
    const package_name = try extensionPackageName(testing.allocator, name);
    defer testing.allocator.free(package_name);

    try testing.expect(package_name.len <= 32);
    try testing.expect(std.mem.startsWith(u8, package_name, "zttp_ext_very"));
    try testing.expect(std.mem.findScalar(u8, package_name, '-') == null);
}

test "init --extension preserves a pre-existing build.zig" {
    const testing = std.testing;

    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "alpha");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "alpha/build.zig", "user build\n");

    try testing.expectError(error.ScaffoldTargetExists, scaffoldExtension(testing.allocator, "alpha"));
    const build_zig = try zts.file_io.readFile(testing.allocator, "alpha/build.zig", 1024);
    defer testing.allocator.free(build_zig);
    try testing.expectEqualStrings("user build\n", build_zig);
    try testing.expectError(error.FileNotFound, std.Io.Dir.access(std.Io.Dir.cwd(), io, "alpha/zttp-module.json", .{}));
}

test "init preserves a pre-existing README" {
    const testing = std.testing;
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "demo");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "demo/README.md", "user readme\n");

    try testing.expectError(error.ScaffoldTargetExists, scaffoldProject(testing.allocator, "demo", .basic));
    const readme = try zts.file_io.readFile(testing.allocator, "demo/README.md", 1024);
    defer testing.allocator.free(readme);
    try testing.expectEqualStrings("user readme\n", readme);
    try testing.expectError(error.FileNotFound, std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/zttp.json", .{}));
}

test "init refuses a pre-existing gitignore in a named project" {
    const testing = std.testing;

    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "demo");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "demo/.gitignore", "user rules\n");
    try testing.expectError(error.ScaffoldTargetExists, scaffoldProject(testing.allocator, "demo", .basic));

    const contents = try zts.file_io.readFile(testing.allocator, "demo/.gitignore", 1024);
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("user rules\n", contents);
}

test "init preserves a pre-existing handler" {
    const testing = std.testing;
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "demo/src");
    try zts.file_io.writeFileCreateExclusive(testing.allocator, "demo/src/handler.ts", "user handler\n");

    try testing.expectError(error.ScaffoldTargetExists, scaffoldProject(testing.allocator, "demo", .basic));
    const handler = try zts.file_io.readFile(testing.allocator, "demo/src/handler.ts", 1024);
    defer testing.allocator.free(handler);
    try testing.expectEqualStrings("user handler\n", handler);
    try testing.expectError(error.FileNotFound, std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/zttp.json", .{}));
}

test "init scaffolds into a clean existing directory" {
    const testing = std.testing;
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(io, "demo");
    try scaffoldProject(testing.allocator, "demo", .basic);

    try std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/zttp.json", .{});
    try std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/src/handler.ts", .{});
    try std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/README.md", .{});
}

test "initCommand scaffolds the v1 project layout" {
    const testing = std.testing;

    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try scaffoldProject(testing.allocator, "demo", .api);

    const expected = [_][]const u8{
        "demo/zttp.json",
        "demo/src/handler.ts",
        "demo/tests/handler.test.jsonl",
        "demo/public/.keep",
        "demo/.gitignore",
        "demo/README.md",
    };
    for (expected) |path| {
        try std.Io.Dir.access(std.Io.Dir.cwd(), io, path, .{});
    }

    const handler = try zts.file_io.readFile(testing.allocator, "demo/src/handler.ts", 64 * 1024);
    defer testing.allocator.free(handler);
    try testing.expect(std.mem.find(u8, handler, "function handler(req: Request): Guardrails<Response>") != null);
}

test "initCommand --expert scaffolds and asks the dispatcher to enter expert mode" {
    const testing = std.testing;

    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    const outcome = try initCommand(testing.allocator, &.{ "demo", "--expert" });
    try testing.expect(outcome.enter_expert);
    try testing.expectEqualStrings("demo", outcome.project_name.?);

    // --expert still scaffolds the project before the handoff.
    try std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/src/handler.ts", .{});
    try std.Io.Dir.access(std.Io.Dir.cwd(), io, "demo/tests/handler.test.jsonl", .{});

    // Without --expert there is no handoff.
    const plain = try initCommand(testing.allocator, &.{"demo2"});
    try testing.expect(!plain.enter_expert);
    try testing.expect(plain.project_name == null);
}

test "initCommand writes template-specific starter README files" {
    const testing = std.testing;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try @import("proof_ledger.zig").chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try scaffoldProject(testing.allocator, "api-demo", .api);

    const api_readme = try zts.file_io.readFile(testing.allocator, "api-demo/README.md", 64 * 1024);
    defer testing.allocator.free(api_readme);
    try testing.expect(std.mem.find(u8, api_readme, "# zttp API app") != null);
    try testing.expect(std.mem.find(u8, api_readme, "curl http://127.0.0.1:3000/health") != null);
}

/// Census of the TypeScript that `zttp init` writes: each source runs through
/// the real check and must produce no error and no warning. A source that
/// fails today sits in `census_known_failures` with the codes it fails with.
/// The list ratchets: a listed source that passes, or fails with a code outside
/// its row, fails the census.
const CensusMember = struct { name: []const u8, path: []const u8, template: []const u8 };
const CensusFailure = struct { name: []const u8, codes: []const []const u8 };

// The extension handler returns a plain `Response`, with no `Proof` capsule
// (ZTS500). Its `greet` result reaches the response body as credential data
// (ZTS401). `zts compile --module-manifest zttp-module.json handler.ts` on a
// fresh `zttp init --extension demo` reports the same ZTS401, so the missing
// manifest is not its cause.
const census_known_failures = [_]CensusFailure{
    .{ .name = "extension_handler_ts_template", .codes = &.{ "ZTS401", "ZTS500" } },
};

const CensusNoSiblings = struct {
    fn read(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return error.FileNotFound;
    }
};

/// The codes of every error and warning diagnostic the real check reports for
/// `source`. An analyzer failure counts as the code `analyzer:<error name>`.
fn censusCodes(arena: std.mem.Allocator, member: CensusMember, source: []const u8) ![]const []const u8 {
    const precompile = @import("zts_cli").precompile;
    var context: u8 = 0;
    const path = try std.fs.path.join(arena, &.{ "/init-census", member.path });
    var result = try precompile.runCheckOnlyFromSourceWithOptions(arena, source, path, .{
        .json_mode = true,
        .import_reader = .{ .context = &context, .read = CensusNoSiblings.read },
    });
    defer result.deinit(arena);
    var codes: std.ArrayList([]const u8) = .empty;
    if (result.analyzer_error) |err| {
        const code = try arena.print("analyzer:{s}", .{@errorName(err)});
        try codes.append(arena, code);
    }
    for (result.json_diagnostics.items) |d| {
        const blocking = std.mem.eql(u8, d.severity, "error") or std.mem.eql(u8, d.severity, "warning");
        if (!blocking) continue;
        try codes.append(arena, try arena.dupe(u8, d.code));
    }
    return codes.items;
}

test "init scaffolds pass the real check with no error and no warning" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const members = [_]CensusMember{
        .{ .name = "basicHandler", .path = "src/handler.ts", .template = basicHandler },
        .{ .name = "apiHandler", .path = "src/handler.ts", .template = apiHandler },
        .{ .name = "extension_handler_ts_template", .path = "handler.ts", .template = extension_handler_ts_template },
    };
    var checked: usize = 0;
    var failed = false;
    for (members) |member| {
        const source = try std.mem.replaceOwned(u8, arena, member.template, "{{name}}", "demo");
        const codes = try censusCodes(arena, member, source);
        checked += 1;
        var row: ?CensusFailure = null;
        for (census_known_failures) |known| {
            if (std.mem.eql(u8, known.name, member.name)) row = known;
        }
        if (row) |known| {
            if (codes.len == 0) {
                std.debug.print("init census: {s} is listed as failing and now passes\n", .{member.name});
                failed = true;
            }
            for (codes) |code| {
                var listed = false;
                for (known.codes) |k| listed = listed or std.mem.eql(u8, k, code);
                if (!listed) {
                    std.debug.print("init census: {s} fails with unlisted code {s}\n", .{ member.name, code });
                    failed = true;
                }
            }
        } else if (codes.len != 0) {
            for (codes) |code| std.debug.print("init census: {s} fails with {s}\n", .{ member.name, code });
            failed = true;
        }
    }
    try testing.expectEqual(@as(usize, 3), checked);
    try testing.expect(!failed);
}
