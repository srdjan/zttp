//! Record and compare the public check, compile, build, and deploy surfaces.

const std = @import("std");
const self_extract = @import("self_extract");
const admission = @import("check_compile_parity_admission.zig");
const artifact = @import("check_compile_parity_artifact.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const golden_path = "packages/tools/src/check_compile_parity_golden.jsonl";
const minimum_inputs = 267;
const minimum_clean_admissions = 78;
const minimum_admissions_with_check_errors = 32;
const max_record_bytes = 16 * 1024 * 1024;
const source_limit: Io.Limit = .limited(10 * 1024 * 1024);
const output_limit: Io.Limit = .limited(4 * 1024 * 1024);
const FileSet = std.StringHashMapUnmanaged(void);

const Command = enum { check, check_json, compile, compile_unverified, build, deploy };

const Output = struct {
    path: []const u8,
    kind: enum { text, generated_zig, executable, ledger },
    bytes: ?[]const u8 = null,
    bytecode_sha256: ?[]const u8 = null,
    file_sha256: ?[]const u8 = null,
};

const Row = struct {
    input: []const u8,
    command: Command,
    status: u8,
    stdout: []const u8,
    stderr: []const u8,
    outputs: []const Output,
};

const AdmissionCensus = struct {
    clean_checks: usize = 0,
    refused_checks: usize = 0,
    compile_refusals: usize = 0,
    helpers: usize = 0,
    graphs: usize = 0,

    fn add(census: *AdmissionCensus, allocator: Allocator, runner: Runner, path: []const u8, check: Row, compile: Row) !void {
        if (compile.status != 0) {
            census.compile_refusals += 1;
            return;
        }
        errdefer std.debug.print("check/compile parity: admission comparison failed for {s}\n", .{path});
        const source = try runner.corpus.readFileAlloc(runner.io, path, allocator, source_limit);
        defer allocator.free(source);
        switch (try admission.compare(allocator, source, path)) {
            .handler => {
                if (try checkSucceeded(allocator, check)) {
                    census.clean_checks += 1;
                } else {
                    census.refused_checks += 1;
                }
            },
            .helper => census.helpers += 1,
            .graph => census.graphs += 1,
        }
    }

    fn finish(census: AdmissionCensus) !void {
        std.debug.print("check/compile parity: admission matches for {d} direct handlers ({d} clean checks, {d} later check refusals)\n", .{
            census.clean_checks + census.refused_checks, census.clean_checks, census.refused_checks,
        });
        std.debug.print("check/compile parity: exclusions by count: compile refusals {d}, helper files {d}, module graphs {d}\n", .{
            census.compile_refusals, census.helpers, census.graphs,
        });
        if (census.clean_checks < minimum_clean_admissions or
            census.refused_checks < minimum_admissions_with_check_errors)
        {
            return error.IncompleteAdmissionInventory;
        }
    }
};

fn checkSucceeded(allocator: Allocator, check: Row) !bool {
    const Severity = enum { advisory, warning, @"error" };
    const Diagnostic = struct { severity: Severity };
    const CheckOutput = struct {
        success: bool,
        diagnostics: []const Diagnostic,
        proof: ?struct { spec_diagnostics: []const Diagnostic } = null,
    };
    const output = try std.json.parseFromSlice(CheckOutput, allocator, check.stdout, .{ .ignore_unknown_fields = true });
    defer output.deinit();
    if (output.value.success != (check.status == 0)) return error.CheckStatusDisagreesWithJson;
    if (!output.value.success) return false;
    for (output.value.diagnostics) |diagnostic| {
        if (diagnostic.severity == .@"error") return error.SuccessWithCheckError;
    }
    if (output.value.proof) |proof| {
        for (proof.spec_diagnostics) |diagnostic| {
            if (diagnostic.severity == .@"error") return error.SuccessWithCheckError;
        }
    }
    return true;
}

const Record = union(enum) {
    write: struct { path: []const u8, bytes: std.ArrayList(u8) = .empty },
    compare: Lines,

    const Lines = std.mem.SplitIterator(u8, .scalar);

    fn add(record: *Record, allocator: Allocator, arena: Allocator, row: Row) !void {
        const line = try std.json.Stringify.valueAlloc(arena, row, .{ .emit_null_optional_fields = false });
        switch (record.*) {
            .write => |*target| {
                try target.bytes.appendSlice(allocator, line);
                try target.bytes.append(allocator, '\n');
            },
            .compare => |*lines| {
                compareLine(lines.next(), line) catch |err| {
                    std.debug.print("check/compile parity: {s} {s}: {s}\n", .{
                        row.input, @tagName(row.command), @errorName(err),
                    });
                    return err;
                };
            },
        }
    }
};

fn compareLine(expected: ?[]const u8, actual: []const u8) !void {
    const line = expected orelse return error.IncompleteInventory;
    if (line.len == 0) return error.IncompleteInventory;
    if (!std.mem.eql(u8, line, actual)) return error.ParityChanged;
}

const Runner = struct {
    io: Io,
    scratch: []const u8,
    corpus: Dir,
    zts: []const u8,
    zttp: []const u8,
    child_env: *const std.process.Environ.Map,

    fn capture(
        self: Runner,
        arena: Allocator,
        cwd_path: []const u8,
        input: []const u8,
        logical_input: []const u8,
        command: Command,
        inputs: FileSet,
    ) !Row {
        errdefer std.debug.print("check/compile parity: capture failed for {s} {s}\n", .{
            logical_input, @tagName(command),
        });
        var cwd = try Dir.cwd().openDir(self.io, cwd_path, .{});
        defer cwd.close(self.io);
        try cwd.deleteTree(self.io, "out");
        try cwd.deleteTree(self.io, ".zttp");
        try cwd.createDir(self.io, "out", .default_dir);

        const argv: []const []const u8 = switch (command) {
            .check => &.{ self.zts, "check", input },
            .check_json => &.{ self.zts, "check", "--json", input },
            .compile => &.{ self.zts, "compile", "--verify", "--contract", input, "out/handler.zig" },
            .compile_unverified => &.{ self.zts, "compile", "--contract", input, "out/handler.zig" },
            .build => &.{ self.zttp, "build", "--no-attest", "-o", "out/artifact" },
            .deploy => &.{ self.zttp, "deploy", "--target", "local", "--no-attest" },
        };
        const result = try std.process.run(arena, self.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd_path },
            .environ_map = self.child_env,
            .stdout_limit = output_limit,
            .stderr_limit = output_limit,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
        const status = switch (result.term) {
            .exited => |status| status,
            else => return error.CliDidNotExit,
        };
        return .{
            .input = logical_input,
            .command = command,
            .status = status,
            .stdout = try self.stableBytes(arena, result.stdout),
            .stderr = try self.stableBytes(arena, result.stderr),
            .outputs = try self.collectOutputs(arena, cwd, cwd_path, inputs),
        };
    }

    fn stableBytes(self: Runner, arena: Allocator, bytes: []const u8) ![]const u8 {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.NonUtf8Output;
        return std.mem.replaceOwned(u8, arena, bytes, self.scratch, "$SCRATCH");
    }

    fn collectOutputs(
        self: Runner,
        arena: Allocator,
        cwd: Dir,
        cwd_path: []const u8,
        inputs: FileSet,
    ) ![]const Output {
        var dir = try cwd.openDir(self.io, ".", .{ .iterate = true });
        defer dir.close(self.io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        var seen_inputs: usize = 0;
        var outputs: std.ArrayList(Output) = .empty;
        while (try walker.next(self.io)) |entry| {
            if (entry.kind == .directory) continue;
            if (entry.kind != .file) return error.UnexpectedOutputKind;
            if (inputs.contains(entry.path)) {
                seen_inputs += 1;
                continue;
            }
            if (!std.mem.startsWith(u8, entry.path, "out/") and !std.mem.startsWith(u8, entry.path, ".zttp/")) {
                std.debug.print("check/compile parity: unexpected output outside out or .zttp: {s}\n", .{entry.path});
                return error.UnexpectedOutputPath;
            }
            const path = try arena.dupe(u8, entry.path);
            try outputs.append(arena, try self.readOutput(arena, cwd, cwd_path, path));
        }
        if (seen_inputs != inputs.count()) return error.MissingInputFile;
        std.mem.sort(Output, outputs.items, {}, outputLessThan);
        return outputs.items;
    }

    fn readOutput(self: Runner, arena: Allocator, cwd: Dir, cwd_path: []const u8, path: []const u8) !Output {
        if (std.mem.eql(u8, path, ".zttp/proofs.jsonl")) return .{ .path = path, .kind = .ledger };
        if (std.mem.eql(u8, path, "out/artifact") or std.mem.startsWith(u8, path, ".zttp/deploy/") or
            std.mem.startsWith(u8, path, ".zttp/build/"))
        {
            const absolute = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ cwd_path, path }, 0);
            const payload = try self_extract.detectPath(arena, absolute) orelse return error.NoArtifactPayload;
            if (payload.attestation_jws != null) return error.ExpectedUnsignedArtifact;
            return .{
                .path = path,
                .kind = .executable,
                .bytes = try self.stableBytes(arena, payload.contract_json orelse return error.NoArtifactContract),
                .bytecode_sha256 = try arena.dupe(u8, &artifact.executable(payload.bytecode, payload.dep_bytecodes)),
            };
        }
        const bytes = try cwd.readFileAlloc(self.io, path, arena, output_limit);
        if (std.mem.eql(u8, path, "out/handler.zig")) {
            const digest = std.crypto.hash.sha2.Sha256;
            var file_hash: [digest.digest_length]u8 = undefined;
            digest.hash(try self.stableBytes(arena, bytes), &file_hash, .{});
            return .{
                .path = path,
                .kind = .generated_zig,
                .bytecode_sha256 = try arena.dupe(u8, &try artifact.compiled(arena, bytes)),
                .file_sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(file_hash, .lower)),
            };
        }
        return .{ .path = path, .kind = .text, .bytes = try self.stableBytes(arena, bytes) };
    }

    fn project(self: Runner, allocator: Allocator, record: *Record, case: Project) !void {
        var local = std.heap.ArenaAllocator.init(allocator);
        defer local.deinit();
        const a = local.allocator();
        const fixture_path = try std.fs.path.join(a, &.{ self.scratch, "fixtures", case.name });
        try Dir.cwd().createDirPath(self.io, fixture_path);
        var dir = try Dir.cwd().openDir(self.io, fixture_path, .{});
        defer dir.close(self.io);
        var inputs: FileSet = .empty;
        try dir.writeFile(self.io, .{ .sub_path = "zttp.json", .data = "{ \"entry\": \"handler.ts\", \"port\": 3000 }\n" });
        try inputs.put(a, "zttp.json", {});
        for (case.files) |file| {
            try dir.writeFile(self.io, .{ .sub_path = file.path, .data = file.bytes });
            try inputs.put(a, file.path, {});
        }
        if (case.corpus_source) |source| {
            try self.corpus.copyFile(source, dir, "handler.ts", self.io, .{});
            try inputs.put(a, "handler.ts", {});
        }
        const name = try std.fmt.allocPrint(a, "fixtures/{s}/handler.ts", .{case.name});
        for (case.commands) |command| {
            try record.add(allocator, a, try self.capture(a, fixture_path, "handler.ts", name, command, inputs));
        }
    }
};

const Project = struct {
    name: []const u8,
    files: []const struct { path: []const u8, bytes: []const u8 } = &.{},
    corpus_source: ?[]const u8 = null,
    commands: []const Command,
};

const projects: []const Project = &.{
    .{
        .name = "clean",
        .files = &.{
            .{ .path = "handler.ts", .bytes =
            \\import { left } from "./left.ts";
            \\import { right } from "./right.ts";
            \\
            \\export function handler(req: Request): Proof<Response, "deterministic"> {
            \\  return Response.text([left(), right()].join(""));
            \\}
            \\
            },
            .{ .path = "left.ts", .bytes = "export function left(): string {\n  return \"left\";\n}\n" },
            .{ .path = "right.ts", .bytes = "export function right(): string {\n  return \"right\";\n}\n" },
        },
        .commands = &.{ .compile, .build, .deploy },
    },
    .{
        .name = "dependency-refusal",
        .files = &.{
            .{ .path = "handler.ts", .bytes =
            \\import { value } from "./dep.ts";
            \\export function handler(req: Request): Response {
            \\  return Response.text(String(value()));
            \\}
            \\
            },
            .{ .path = "dep.ts", .bytes =
            \\export function value(): number {
            \\  if (5) { return 1; }
            \\  return 2;
            \\}
            \\
            },
        },
        .commands = &.{ .build, .deploy },
    },
    .{
        .name = "check-refusal",
        .files = &.{.{ .path = "handler.ts", .bytes =
        \\export function handler(req: Request): Proof<Response, "deterministic"> {
        \\  return Response.json({ now: Date.now() });
        \\}
        \\
        }},
        .commands = &.{ .check, .compile, .build, .deploy },
    },
    .{
        .name = "verification-refusal",
        .corpus_source = "tests/corpus/check/bad/unchecked_result.ts",
        .commands = &.{ .check, .compile, .compile_unverified, .build },
    },
};

fn outputLessThan(_: void, lhs: Output, rhs: Output) bool {
    return std.mem.lessThan(u8, lhs.path, rhs.path);
}

fn git(allocator: Allocator, io: Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(allocator, io, .{ .argv = argv, .stdout_limit = output_limit, .stderr_limit = output_limit });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("check/compile parity: git failed: {s}\n", .{result.stderr});
        return error.GitFailed;
    }
    return result.stdout;
}

fn isRevision(text: []const u8) bool {
    if (text.len != 40 and text.len != 64) return false;
    for (text) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn openRecord(allocator: Allocator, io: Io, mode: ?[]const u8, path: []const u8) !Record {
    if (mode) |flag| if (std.mem.eql(u8, flag, "--record")) {
        const text = try git(allocator, io, &.{ "git", "rev-parse", "HEAD" });
        defer allocator.free(text);
        const revision = std.mem.trimEnd(u8, text, "\n");
        if (!isRevision(revision)) return error.InvalidSourceRevision;
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(allocator);
        const header = try std.json.Stringify.valueAlloc(allocator, .{ .source_revision = revision }, .{});
        defer allocator.free(header);
        try bytes.appendSlice(allocator, header);
        try bytes.append(allocator, '\n');
        return .{ .write = .{ .path = path, .bytes = bytes } };
    };
    const bytes = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_record_bytes));
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next() orelse return error.IncompleteInventory;
    const meta = try std.json.parseFromSlice(struct { source_revision: []const u8 }, allocator, header, .{});
    defer meta.deinit();
    if (!isRevision(meta.value.source_revision)) return error.InvalidSourceRevision;
    return .{ .compare = lines };
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("check/compile parity: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    defer args.deinit();
    _ = args.next();
    const zts_arg = args.next() orelse return error.InvalidArguments;
    const zttp_arg = args.next() orelse return error.InvalidArguments;
    const runtime_arg = args.next() orelse return error.InvalidArguments;
    const mode = args.next();
    const target = if (mode) |flag| target: {
        if (!std.mem.eql(u8, flag, "--record") and !std.mem.eql(u8, flag, "--golden")) return error.InvalidArguments;
        break :target args.next() orelse return error.InvalidArguments;
    } else golden_path;
    if (args.next() != null) return error.InvalidArguments;
    var record = try openRecord(a, io, mode, target);

    var entropy: [16]u8 = undefined;
    io.random(&entropy);
    const tmp = init.environ_map.get("TMPDIR") orelse "/tmp";
    const scratch_name = try std.fmt.allocPrint(a, "{s}/zttp-check-parity-{s}", .{ tmp, &std.fmt.bytesToHex(entropy, .lower) });
    try Dir.cwd().createDir(io, scratch_name, Io.File.Permissions.fromMode(0o700));
    defer Dir.cwd().deleteTree(io, scratch_name) catch |err| {
        std.debug.print("check/compile parity: cleanup {s}: {s}\n", .{ scratch_name, @errorName(err) });
    };
    var scratch_dir = try Dir.cwd().openDir(io, scratch_name, .{});
    defer scratch_dir.close(io);
    const scratch = try scratch_dir.realPathFileAlloc(io, ".", a);
    try scratch_dir.createDir(io, "bin", .default_dir);
    try scratch_dir.createDir(io, "home", .default_dir);
    try scratch_dir.createDir(io, "corpus", .default_dir);
    try Dir.cwd().copyFile(zttp_arg, scratch_dir, "bin/zttp", io, .{});
    try Dir.cwd().copyFile(runtime_arg, scratch_dir, "bin/zttp-runtime", io, .{});

    var child_env = std.process.Environ.Map.init(a);
    defer child_env.deinit();
    const home = try std.fs.path.join(a, &.{ scratch, "home" });
    try child_env.put("HOME", home);
    try child_env.put("TMPDIR", scratch);
    try child_env.put("NO_COLOR", "1");
    try child_env.put("LC_ALL", "C");

    var corpus = try scratch_dir.openDir(io, "corpus", .{});
    defer corpus.close(io);
    const runner: Runner = .{
        .io = io,
        .scratch = scratch,
        .corpus = corpus,
        .zts = try Dir.cwd().realPathFileAlloc(io, zts_arg, a),
        .zttp = try std.fs.path.join(a, &.{ scratch, "bin/zttp" }),
        .child_env = &child_env,
    };
    const tracked = try git(a, io, &.{ "git", "ls-files", "-z", "--", "examples", "tests/corpus" });
    var files = std.mem.splitScalar(u8, tracked, 0);
    var source_files: FileSet = .empty;
    var inputs: std.ArrayList([]const u8) = .empty;
    while (files.next()) |path| {
        if (path.len == 0) continue;
        try Dir.cwd().copyFile(path, corpus, path, io, .{ .make_path = true });
        try source_files.put(a, path, {});
        if (std.mem.endsWith(u8, path, ".ts")) try inputs.append(a, path);
    }
    if (inputs.items.len < minimum_inputs) return error.IncompleteInventory;
    const corpus_path = try std.fs.path.join(a, &.{ scratch, "corpus" });
    var census: AdmissionCensus = .{};
    for (inputs.items) |path| {
        var local = std.heap.ArenaAllocator.init(init.gpa);
        defer local.deinit();
        const row_allocator = local.allocator();
        try record.add(a, row_allocator, try runner.capture(row_allocator, corpus_path, path, path, .check, source_files));
        const check = try runner.capture(row_allocator, corpus_path, path, path, .check_json, source_files);
        try record.add(a, row_allocator, check);
        const compile = try runner.capture(row_allocator, corpus_path, path, path, .compile, source_files);
        try record.add(a, row_allocator, compile);
        try census.add(row_allocator, runner, path, check, compile);
    }
    for (projects) |case| try runner.project(init.gpa, &record, case);
    try census.finish();
    switch (record) {
        .write => |capture| {
            if (capture.bytes.items.len > max_record_bytes) return error.RecordTooLarge;
            const file = try Dir.cwd().createFile(io, capture.path, .{ .exclusive = true });
            defer file.close(io);
            try file.writeStreamingAll(io, capture.bytes.items);
        },
        .compare => |*lines| {
            if (lines.next()) |line| if (line.len != 0 or lines.next() != null) return error.ExtraInventory;
        },
    }
    std.debug.print("check/compile parity: {d} tracked inputs and {d} CLI projects\n", .{ inputs.items.len, projects.len });
}

test "the comparison rejects missing and changed records" {
    try std.testing.expectError(error.IncompleteInventory, compareLine(null, "row"));
    try std.testing.expectError(error.ParityChanged, compareLine(
        "{\"status\":1,\"outputs\":[]}",
        "{\"status\":0,\"outputs\":[]}",
    ));
    try std.testing.expectError(error.ParityChanged, compareLine(
        "{\"contract\":\"{\\\"version\\\":18}\"}",
        "{\"contract\":\"{\\\"version\\\":19}\"}",
    ));
}

test {
    _ = artifact;
}
