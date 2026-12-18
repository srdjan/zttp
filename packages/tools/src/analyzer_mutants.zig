//! Runs the committed mutation probes against the analyzer test suites.
//!
//! `packages/zts` has build roots with build-time imports, so one package copy
//! and `zig test` cannot build it. This runner copies the tracked repository
//! files into one snapshot. Each worker takes a private copy of that snapshot,
//! applies one substitution at a time, runs the table's `zig build` steps,
//! and reads the failed test names from the output.
//! A row is killed only when every name in its `killed_by` list failed.
//!
//! Each row restores its file before the worker takes another row.
//! Each build gets a fresh local Zig cache: a reused cache
//! gave stale verdicts in the proof-checker runner, and a cached step runs no
//! test, so the unmutated build could not show its test count. A row
//! recompiles the analyzers in any case, so a warm cache saves no time.
//!
//! The floor needs a clean unmutated build: `passed + skipped == total` and
//! `passed >= minimum_tests`. A skip never counts toward the minimum. The
//! `zig build` summary gives `P/T tests passed (S skipped)`. The `test-cli`
//! step uses `cli_test_runner.zig`, whose tests are not in that count. The
//! runner reads its `test-cli: done` line, adds its counts, and reads each
//! failed name from its `test-cli: FAIL [i/n] <name>: <error>` line. A table
//! that names `test-cli` fails the floor when that line is absent.

const std = @import("std");

const Mutant = struct {
    id: []const u8,
    file: []const u8,
    old: []const u8,
    new: []const u8,
    killed_by: []const []const u8,
    equivalent: ?[]const u8,
};

const Table = struct {
    steps: []const []const u8,
    minimum_tests: usize,
    rows: []const Mutant,
    optimize_safe: bool = false,
};

// Read at run time, not @import-ed, for the reason recorded in proof_checker_mutants.zig.
const open_prefix = "OPEN:";
const max_workers = 4;
const output_limit: std.Io.Limit = .limited(64 * 1024 * 1024);
const run_timeout_seconds: i64 = 900;
const run_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(run_timeout_seconds), .clock = .awake } };

/// Runs `argv` in `cwd` under one wall-time limit that holds through process
/// exit. A child that is still running at the limit is killed, and the result
/// is `error.Timeout`. `std.process.run` applies its timeout to each read and
/// waits for exit with no limit.
fn runBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    limit: std.Io.Timeout,
) !std.process.RunResult {
    const deadline = limit.toDeadline(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    while (multi_reader.fill(64, deadline)) |_| {
        for (0..2) |stream| {
            if (multi_reader.reader(stream).buffered().len > output_limit.toInt().?) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    // The streams can close before the child exits, so the wait races the
    // limit. A canceled wait would release the child without killing it.
    const Race = union(enum) {
        exit: std.process.Child.WaitError!std.process.Child.Term,
        limit: std.Io.Cancelable!void,
    };
    var race_buffer: [2]Race = undefined;
    var race: std.Io.Select(Race) = .init(io, &race_buffer);
    defer race.cancelDiscard();
    const pid = child.id.?;
    try race.concurrent(.limit, std.Io.Timeout.sleep, .{ deadline, io });
    try race.concurrent(.exit, std.process.Child.wait, .{ &child, io });
    const term = switch (try race.await()) {
        .exit => |exit| try exit,
        .limit => {
            // Killing the child ends the wait, which reaps it.
            std.posix.kill(pid, .KILL) catch {};
            _ = try race.await();
            return error.Timeout;
        },
    };

    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer allocator.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    return .{ .stdout = stdout, .stderr = stderr, .term = term };
}

const Outcome = enum {
    pending,
    killed,
    survived,
    unmatched,
    no_compile,
    timeout,
    no_apply,
    harness_error,
};

const Result = struct {
    outcome: Outcome = .pending,
    detail: []u8 = &.{},
    failed_names: []u8 = &.{},
    match_count: usize = 0,
    failed_count: usize = 0,
    seconds: u64 = 0,

    fn deinit(result: Result, allocator: std.mem.Allocator) void {
        allocator.free(result.detail);
        allocator.free(result.failed_names);
    }
};

const Work = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cache_root: []const u8,
    rows: []const Mutant,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        if (err != error.GateFailed and err != error.InvalidArguments) {
            std.debug.print("analyzer mutants: {s}\n", .{@errorName(err)});
        }
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    const zig_arg = args.next() orelse return usage();
    const repo_arg = args.next() orelse return usage();
    const list_arg = args.next() orelse return usage();
    const requested_workers = if (args.next()) |count|
        std.fmt.parseUnsigned(usize, count, 10) catch return usage()
    else
        1;
    if (requested_workers == 0 or requested_workers > max_workers) return usage();
    if (args.next() != null) return usage();

    var table_arena = std.heap.ArenaAllocator.init(allocator);
    defer table_arena.deinit();
    const table = loadTable(table_arena.allocator(), io, list_arg) catch return error.GateFailed;
    if (!validateTable(table)) return error.GateFailed;

    const zig_exe = try std.Io.Dir.cwd().realPathFileAlloc(io, zig_arg, allocator);
    defer allocator.free(zig_exe);
    const repo_path = try std.Io.Dir.cwd().realPathFileAlloc(io, repo_arg, allocator);
    defer allocator.free(repo_path);

    const temp_path = try createPrivateTemp(allocator, io, init.environ_map);
    defer allocator.free(temp_path);
    defer std.Io.Dir.cwd().deleteTree(io, temp_path) catch |err| {
        std.debug.print("analyzer mutants: could not remove {s}: {s}\n", .{ temp_path, @errorName(err) });
    };

    const listing = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "ls-files", "-z" },
        .cwd = .{ .path = repo_path },
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
    });
    defer allocator.free(listing.stdout);
    defer allocator.free(listing.stderr);
    if (!termSucceeded(listing.term)) return error.GitListFailed;

    const snapshot_path = try std.fs.path.join(allocator, &.{ temp_path, "snapshot" });
    defer allocator.free(snapshot_path);
    const copied = copyTrackedFiles(io, listing.stdout, repo_path, snapshot_path) catch |err| {
        std.debug.print("analyzer mutants: could not copy the tracked files: {s}\n", .{@errorName(err)});
        return error.GateFailed;
    };
    std.debug.print("analyzer mutants: copied {d} tracked files\n", .{copied});

    const worker_count = @min(requested_workers, table.rows.len);
    var paths: [max_workers][]u8 = @splat(&.{});
    const worker_paths = paths[0..worker_count];
    defer for (worker_paths) |path| allocator.free(path);
    // Make every worker copy before the baseline build can write to the snapshot.
    for (worker_paths, 0..) |*path, index| {
        path.* = try allocator.print("{s}/worker-{d}", .{ temp_path, index });
        if (try copyTrackedFiles(io, listing.stdout, snapshot_path, path.*) != copied) {
            return error.IncompleteWorkerCopy;
        }
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, zig_exe);
    try argv.appendSlice(allocator, &.{ "build", "-j4" });
    if (table.optimize_safe) try argv.append(allocator, "-Doptimize=safe");
    try argv.appendSlice(allocator, table.steps);
    try argv.append(allocator, "--cache-dir");

    const cache_root = try std.fs.path.join(allocator, &.{ temp_path, "caches" });
    defer allocator.free(cache_root);
    try std.Io.Dir.cwd().createDir(io, cache_root, std.Io.File.Permissions.fromMode(0o700));
    const floor_cache = try freshCache(allocator, io, cache_root, "cache-floor");
    defer allocator.free(floor_cache);
    const floor_ok = runFloor(allocator, io, argv.items, floor_cache, snapshot_path, table.minimum_tests, contains(table.steps, "test-cli")) catch |err| {
        std.debug.print("analyzer mutants: floor could not run: {s}\n", .{@errorName(err)});
        return error.GateFailed;
    };
    try std.Io.Dir.cwd().deleteTree(io, floor_cache);
    if (!floor_ok) return error.GateFailed;

    const results = try allocator.alloc(Result, table.rows.len);
    defer allocator.free(results);
    @memset(results, .{});
    defer for (results) |result| result.deinit(std.heap.smp_allocator);

    var work = Work{
        .allocator = std.heap.smp_allocator,
        .io = io,
        .argv = argv.items,
        .cache_root = cache_root,
        .rows = table.rows,
        .results = results,
    };
    std.debug.print("analyzer mutants: running {d} rows with {d} workers\n", .{ table.rows.len, worker_count });
    {
        var threads: [max_workers]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (worker_paths) |path| {
            threads[started] = try std.Thread.spawn(.{}, worker, .{ &work, path });
            started += 1;
        }
    }

    if (printReport(table.rows, results)) return error.GateFailed;
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: analyzer-mutants <zig-exe> <repository-root> <mutant-table.zon> [workers: 1-{d}]\n", .{max_workers});
    return error.InvalidArguments;
}

fn createPrivateTemp(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
) ![]u8 {
    const temp_root = environ.get("TMPDIR") orelse "/tmp";
    const stamp: u64 = @intCast(std.Io.Clock.real.now(io).toNanoseconds());
    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        const name = try allocator.print("zttp-analyzer-mutants-{x}-{d}", .{ stamp, attempt });
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ temp_root, name });
        std.Io.Dir.cwd().createDir(io, path, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => {
                allocator.free(path);
                return err;
            },
        };
        return path;
    }
    return error.CouldNotCreateTemporaryDirectory;
}

/// Creates an empty cache directory for one build and returns its real path.
fn freshCache(allocator: std.mem.Allocator, io: std.Io, temp_path: []const u8, name: []const u8) ![:0]u8 {
    const path = try std.fs.path.join(allocator, &.{ temp_path, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().createDir(io, path, std.Io.File.Permissions.fromMode(0o700));
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator);
}

/// Copies the files that `git ls-files` lists. A listed file that the working
/// tree deleted is skipped.
fn copyTrackedFiles(io: std.Io, manifest: []const u8, repo_path: []const u8, copy_path: []const u8) !usize {
    try std.Io.Dir.cwd().createDirPath(io, copy_path);
    var source = try std.Io.Dir.cwd().openDir(io, repo_path, .{});
    defer source.close(io);
    var dest = try std.Io.Dir.cwd().openDir(io, copy_path, .{});
    defer dest.close(io);

    var copied: usize = 0;
    var names = std.mem.splitScalar(u8, manifest, 0);
    while (names.next()) |name| {
        if (name.len == 0) continue;
        source.copyFile(name, dest, name, io, .{ .make_path = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        copied += 1;
    }
    return copied;
}

fn runFloor(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_argv: []const []const u8,
    cache_path: []const u8,
    copy_path: []const u8,
    minimum_tests: usize,
    needs_cli: bool,
) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, base_argv);
    try argv.appendSlice(allocator, &.{ cache_path, "--summary", "all" });

    const baseline = runBounded(allocator, io, argv.items, .{ .path = copy_path }, run_timeout) catch |err| {
        std.debug.print("analyzer mutants: unmutated build failed to run: {s}\n", .{@errorName(err)});
        return false;
    };
    defer allocator.free(baseline.stdout);
    defer allocator.free(baseline.stderr);

    if (!termSucceeded(baseline.term)) {
        std.debug.print("analyzer mutants: unmutated build failed\n{s}{s}\n", .{ tail(baseline.stdout), tail(baseline.stderr) });
        return false;
    }
    // A table of `test-cli` alone has no `tests passed` text in the summary.
    var counts = parseTestCounts(baseline.stderr) orelse parseTestCounts(baseline.stdout) orelse none: {
        if (!needs_cli) {
            std.debug.print("analyzer mutants: floor failed: the unmutated build reported no test count\n", .{});
            return false;
        }
        break :none TestCounts{ .passed = 0, .total = 0, .skipped = 0 };
    };
    if (needs_cli) {
        const cli = parseCliCounts(baseline.stderr) orelse parseCliCounts(baseline.stdout) orelse {
            std.debug.print("analyzer mutants: floor failed: the unmutated build printed no test-cli done line, so the step may not have run\n", .{});
            return false;
        };
        if (cli.failed != 0 or cli.leaked != 0 or cli.logged_errors != 0) {
            std.debug.print(
                "analyzer mutants: floor failed: test-cli reported {d} failed, {d} leaked, {d} logged errors\n",
                .{ cli.failed, cli.leaked, cli.logged_errors },
            );
            return false;
        }
        counts = addCliCounts(counts, cli);
    }
    if (counts.passed + counts.skipped != counts.total or counts.passed < minimum_tests) {
        if (counts.skipped == 0) {
            std.debug.print(
                "analyzer mutants: floor failed: {d} of {d} tests passed, required {d} tests, all passing\n",
                .{ counts.passed, counts.total, minimum_tests },
            );
        } else {
            std.debug.print(
                "analyzer mutants: floor failed: {d} passed and {d} skipped of {d} tests, required {d} passing tests and none failing\n",
                .{ counts.passed, counts.skipped, counts.total, minimum_tests },
            );
        }
        return false;
    }
    if (counts.skipped == 0) {
        std.debug.print("analyzer mutants: floor passed ({d} tests, required {d})\n", .{ counts.total, minimum_tests });
    } else {
        std.debug.print(
            "analyzer mutants: floor passed ({d} passed, {d} skipped, required {d} passing)\n",
            .{ counts.passed, counts.skipped, minimum_tests },
        );
    }
    return true;
}

const TestCounts = struct { passed: usize, total: usize, skipped: usize };

const CliCounts = struct { passed: usize, skipped: usize, failed: usize, leaked: usize, logged_errors: usize };

/// Adds the `test-cli` counts, which the Build Summary does not include.
fn addCliCounts(counts: TestCounts, cli: CliCounts) TestCounts {
    return .{
        .passed = counts.passed + cli.passed,
        .total = counts.total + cli.passed + cli.skipped + cli.failed,
        .skipped = counts.skipped + cli.skipped,
    };
}

/// Reads the counts of the last `test-cli: done P passed; S skipped; F failed;
/// L leaked; E logged errors` line.
fn parseCliCounts(output: []const u8) ?CliCounts {
    const head = "test-cli: done ";
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.startsWith(u8, trimmed, head)) found = trimmed[head.len..];
    }
    var parts = std.mem.splitSequence(u8, found orelse return null, "; ");
    const passed = leadingCount(parts.next() orelse return null, " passed") orelse return null;
    const skipped = leadingCount(parts.next() orelse return null, " skipped") orelse return null;
    const failed = leadingCount(parts.next() orelse return null, " failed") orelse return null;
    const leaked = leadingCount(parts.next() orelse return null, " leaked") orelse return null;
    const logged_errors = leadingCount(parts.next() orelse return null, " logged errors") orelse return null;
    if (parts.next() != null) return null;
    return .{ .passed = passed, .skipped = skipped, .failed = failed, .leaked = leaked, .logged_errors = logged_errors };
}

fn leadingCount(part: []const u8, suffix: []const u8) ?usize {
    if (!std.mem.endsWith(u8, part, suffix)) return null;
    return std.fmt.parseUnsigned(usize, part[0 .. part.len - suffix.len], 10) catch null;
}

/// Reads `P/T tests passed` and an optional `S skipped` from the last Build
/// Summary line. That line reads `P/T tests passed (S skipped, F failed)`.
fn parseTestCounts(output: []const u8) ?TestCounts {
    const suffix = " tests passed";
    const suffix_at = std.mem.findLast(u8, output, suffix) orelse return null;
    const rest = output[suffix_at + suffix.len ..];
    const line = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
    var total_start = suffix_at;
    while (total_start > 0 and std.ascii.isDigit(output[total_start - 1])) total_start -= 1;
    if (total_start == suffix_at or total_start == 0 or output[total_start - 1] != '/') return null;
    const slash = total_start - 1;
    var passed_start = slash;
    while (passed_start > 0 and std.ascii.isDigit(output[passed_start - 1])) passed_start -= 1;
    if (passed_start == slash) return null;
    return .{
        .passed = std.fmt.parseUnsigned(usize, output[passed_start..slash], 10) catch return null,
        .total = std.fmt.parseUnsigned(usize, output[total_start..suffix_at], 10) catch return null,
        .skipped = parseSkippedCount(line),
    };
}

/// Reads `S` from a `(S skipped, F failed)` tail, or 0 when it has no skipped part.
fn parseSkippedCount(tail_text: []const u8) usize {
    const word_at = std.mem.find(u8, tail_text, " skipped") orelse return 0;
    var start = word_at;
    while (start > 0 and std.ascii.isDigit(tail_text[start - 1])) start -= 1;
    return std.fmt.parseUnsigned(usize, tail_text[start..word_at], 10) catch 0;
}

/// Collects each name from a line of the form `error: '<name>' failed:` or
/// `test-cli: FAIL [i/n] <name>: <error>`. A test name may hold `: `, and a
/// Zig error name does not, so the name ends at the last `: `.
fn parseFailedTests(allocator: std.mem.Allocator, output: []const u8) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    const head = "error: '";
    const foot = "' failed:";
    const cli_head = "test-cli: FAIL [";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.startsWith(u8, trimmed, cli_head)) {
            const bracket = std.mem.find(u8, trimmed, "] ") orelse continue;
            const rest = trimmed[bracket + 2 ..];
            const separator = std.mem.findLast(u8, rest, ": ") orelse continue;
            try names.append(allocator, rest[0..separator]);
            continue;
        }
        if (!std.mem.startsWith(u8, trimmed, head) or !std.mem.endsWith(u8, trimmed, foot)) continue;
        if (trimmed.len < head.len + foot.len) continue;
        try names.append(allocator, trimmed[head.len .. trimmed.len - foot.len]);
    }
    return names.toOwnedSlice(allocator);
}

fn contains(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) return true;
    }
    return false;
}

fn worker(work: *Work, copy_path: []const u8) void {
    const allocator = work.allocator;
    const io = work.io;
    while (true) {
        const index = work.next.fetchAdd(1, .monotonic);
        if (index >= work.rows.len) return;
        const mutant = work.rows[index];
        const result = &work.results[index];
        std.debug.print("analyzer mutants: row {d}/{d} {s}\n", .{ index + 1, work.rows.len, mutant.id });
        const start = std.Io.Clock.awake.now(io);
        const row_cache = freshCache(allocator, io, work.cache_root, mutant.id) catch |err| {
            result.* = harnessError(allocator, err);
            return;
        };
        defer allocator.free(row_cache);

        result.* = runMutant(allocator, io, work.argv, row_cache, copy_path, mutant) catch |err| harnessError(allocator, err);
        const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
        result.seconds = @intCast(@divTrunc(elapsed.toNanoseconds(), std.time.ns_per_s));
        std.Io.Dir.cwd().deleteTree(io, row_cache) catch |err| {
            std.debug.print("analyzer mutants: could not remove cache for {s}: {s}\n", .{ mutant.id, @errorName(err) });
            result.outcome = .harness_error;
            return;
        };
        if (result.outcome == .harness_error or result.outcome == .timeout) return;
    }
}

fn harnessError(allocator: std.mem.Allocator, err: anyerror) Result {
    return .{
        .outcome = .harness_error,
        .detail = allocator.dupe(u8, @errorName(err)) catch &.{},
    };
}

fn runMutant(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_argv: []const []const u8,
    cache_path: []const u8,
    copy_path: []const u8,
    mutant: Mutant,
) !Result {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, base_argv);
    try argv.append(allocator, cache_path);

    const file_path = try std.fs.path.join(allocator, &.{ copy_path, mutant.file });
    defer allocator.free(file_path);
    const source = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .unlimited);
    defer allocator.free(source);
    const match_count = std.mem.count(u8, source, mutant.old);
    if (match_count != 1) return .{ .outcome = .no_apply, .match_count = match_count };

    const changed = try std.mem.replaceOwned(u8, allocator, source, mutant.old, mutant.new);
    defer allocator.free(changed);

    const applied = std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = changed });
    const build: anyerror!std.process.RunResult = if (applied) |_|
        runBounded(allocator, io, argv.items, .{ .path = copy_path }, run_timeout)
    else |err|
        err;
    defer if (build) |child| {
        allocator.free(child.stdout);
        allocator.free(child.stderr);
    } else |_| {};

    // A failed write can still change the file.
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = source }) catch |err| {
        std.debug.print("analyzer mutants: could not restore {s}: {s}\n", .{ mutant.file, @errorName(err) });
        return error.RestoreFailed;
    };
    try applied;
    const run_result = build catch |err| switch (err) {
        error.Timeout => return .{ .outcome = .timeout },
        else => return err,
    };
    if (termSucceeded(run_result.term)) return .{ .outcome = .survived };

    const failed = try parseFailedTests(allocator, run_result.stderr);
    defer allocator.free(failed);
    if (failed.len == 0) {
        return .{
            .outcome = .no_compile,
            .detail = try allocator.print("{s}{s}", .{ tail(run_result.stdout), tail(run_result.stderr) }),
        };
    }

    std.mem.sortUnstable([]const u8, failed, {}, nameLessThan);
    const failed_names = try std.mem.join(allocator, "\n    ", failed);
    errdefer allocator.free(failed_names);
    var missing: std.ArrayList(u8) = .empty;
    defer missing.deinit(allocator);
    for (mutant.killed_by) |name| {
        if (contains(failed, name)) continue;
        try missing.appendSlice(allocator, "\n    did not fail: ");
        try missing.appendSlice(allocator, name);
    }
    return .{
        .outcome = if (missing.items.len == 0) .killed else .unmatched,
        .failed_names = failed_names,
        .failed_count = failed.len,
        .detail = try missing.toOwnedSlice(allocator),
    };
}

fn nameLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn termSucceeded(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn tail(text: []const u8) []const u8 {
    const limit = 4000;
    return if (text.len > limit) text[text.len - limit ..] else text;
}

fn isOpen(mutant: Mutant) bool {
    const reason = mutant.equivalent orelse return false;
    return std.mem.startsWith(u8, reason, open_prefix);
}

fn validateTable(table: Table) bool {
    var valid = true;
    if (table.steps.len == 0) {
        std.debug.print("analyzer mutants: floor failed: table names no build step\n", .{});
        valid = false;
    }
    if (table.rows.len == 0) {
        std.debug.print("analyzer mutants: floor failed: mutant list is empty\n", .{});
        valid = false;
    }
    for (table.rows, 0..) |mutant, index| {
        if (mutant.id.len == 0 or mutant.old.len == 0) {
            std.debug.print("analyzer mutants: floor failed: row {d} has an empty id or old anchor\n", .{index});
            valid = false;
        }
        // The id names the row's cache directory.
        for (mutant.id) |byte| {
            if (std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-') continue;
            std.debug.print("analyzer mutants: floor failed: row id '{s}' may hold only a-z, 0-9, and '-'\n", .{mutant.id});
            valid = false;
            break;
        }
        const escapes = std.mem.startsWith(u8, mutant.file, "/") or
            std.mem.findScalar(u8, mutant.file, '\\') != null or
            std.mem.find(u8, mutant.file, "..") != null;
        if (escapes or !std.mem.endsWith(u8, mutant.file, ".zig")) {
            std.debug.print("analyzer mutants: floor failed: row {s} has invalid file '{s}'\n", .{ mutant.id, mutant.file });
            valid = false;
        }
        if (mutant.equivalent) |reason| {
            if (reason.len == 0) {
                std.debug.print("analyzer mutants: floor failed: row {s} has an empty equivalent reason\n", .{mutant.id});
                valid = false;
            }
            if (mutant.killed_by.len != 0) {
                std.debug.print("analyzer mutants: floor failed: row {s} is equivalent and lists killing tests\n", .{mutant.id});
                valid = false;
            }
        } else if (mutant.killed_by.len == 0) {
            std.debug.print("analyzer mutants: floor failed: row {s} names no killing test and no equivalent reason\n", .{mutant.id});
            valid = false;
        }
        for (table.rows[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, mutant.id)) {
                std.debug.print("analyzer mutants: floor failed: duplicate id {s}\n", .{mutant.id});
                valid = false;
            }
        }
    }
    return valid;
}

fn printReport(rows: []const Mutant, results: []const Result) bool {
    var gate_failed = false;
    var killed: usize = 0;
    var survived: usize = 0;
    var open: usize = 0;
    var equivalent: usize = 0;
    var invalid: usize = 0;

    std.debug.print("\nrow                                       outcome     seconds\n", .{});
    std.debug.print("----------------------------------------  ----------  -------\n", .{});
    for (rows, results) |mutant, result| {
        const label = switch (result.outcome) {
            .killed => if (mutant.equivalent != null) "STALE" else "killed",
            .survived => if (isOpen(mutant)) "open" else if (mutant.equivalent != null) "equivalent" else "SURVIVED",
            .unmatched => "UNMATCHED",
            .no_compile => "NOCOMPILE",
            .timeout => "TIMEOUT",
            .no_apply => "NOAPPLY",
            .harness_error, .pending => "ERROR",
        };
        std.debug.print("{s: <40}  {s: <10}  {d: >7}\n", .{ mutant.id, label, result.seconds });
    }

    std.debug.print("\nproblems:\n", .{});
    for (rows, results) |mutant, result| {
        switch (result.outcome) {
            .killed => {
                killed += 1;
                if (mutant.equivalent != null) {
                    invalid += 1;
                    gate_failed = true;
                    std.debug.print("  {s}: the equivalent row was killed - the reason is stale\n", .{mutant.id});
                }
            },
            .survived => {
                survived += 1;
                if (isOpen(mutant)) {
                    open += 1;
                } else if (mutant.equivalent != null) {
                    equivalent += 1;
                } else {
                    invalid += 1;
                    gate_failed = true;
                    std.debug.print("  {s}: SURVIVED in {s}\n", .{ mutant.id, mutant.file });
                }
            },
            .unmatched => {
                invalid += 1;
                gate_failed = true;
                std.debug.print("  {s}: the step failed, but not every named test failed ({d} tests failed){s}\n", .{ mutant.id, result.failed_count, result.detail });
            },
            .no_compile => {
                invalid += 1;
                gate_failed = true;
                std.debug.print("  {s}: NOCOMPILE - the step failed with no failed test name\n{s}\n", .{ mutant.id, result.detail });
            },
            .timeout => {
                invalid += 1;
                gate_failed = true;
                std.debug.print("  {s}: TIMEOUT after {d} s - a timeout is an error, not a kill\n", .{ mutant.id, run_timeout_seconds });
            },
            .no_apply => {
                invalid += 1;
                gate_failed = true;
                std.debug.print("  {s}: no longer applies - re-anchor it (found {d} matches)\n", .{ mutant.id, result.match_count });
            },
            .harness_error, .pending => {
                invalid += 1;
                gate_failed = true;
                std.debug.print("  {s}: harness error: {s}\n", .{ mutant.id, result.detail });
            },
        }
    }
    if (invalid == 0) std.debug.print("  none\n", .{});

    std.debug.print("\nobserved test failures:\n", .{});
    var any_failed = false;
    for (rows, results) |mutant, result| {
        if (result.failed_count == 0) continue;
        any_failed = true;
        std.debug.print("  {s}:\n    {s}\n", .{ mutant.id, result.failed_names });
    }
    if (!any_failed) std.debug.print("  none\n", .{});

    std.debug.print("\nopen survivors (recorded for later units):\n", .{});
    var any_open = false;
    for (rows, results) |mutant, result| {
        if (result.outcome != .survived or !isOpen(mutant)) continue;
        any_open = true;
        std.debug.print("  {s}\t{s}\n", .{ mutant.id, mutant.equivalent.? });
    }
    if (!any_open) std.debug.print("  none\n", .{});

    std.debug.print(
        "\ntotals: rows {d}, killed {d}, survived {d} (equivalent {d}, open {d}), problems {d}\n",
        .{ rows.len, killed, survived, equivalent, open, invalid },
    );
    return gate_failed;
}

fn loadTable(arena: std.mem.Allocator, io: std.Io, path: []const u8) !Table {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(16 * 1024 * 1024), .of(u8), 0) catch |err| {
        std.debug.print("analyzer mutants: cannot read {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Table, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diag }) catch |err| {
        if (err == error.ParseZon) std.debug.print("analyzer mutants: {s} is not a valid mutant table:\n{f}", .{ path, diag.fmt(path) });
        return err;
    };
}

test "parseFailedTests reads each failed test name and nothing else" {
    const output =
        "error: 'pipeline_tests.test.a guard does not reach an operand' failed:\n" ++
        "       expected 1, found 0\n" ++
        "error: 'pipeline_tests.test.a member read through a record parameter's named field is typed' failed:\n" ++
        "failed command: /tmp/x/zts-compiler --listen=-\n" ++
        "Build Summary: 12/14 steps succeeded (1 failed); 3886/3895 tests passed (9 failed)\n";
    const names = try parseFailedTests(std.testing.allocator, output);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("pipeline_tests.test.a guard does not reach an operand", names[0]);
    try std.testing.expectEqualStrings("pipeline_tests.test.a member read through a record parameter's named field is typed", names[1]);
}

test "parseTestCounts reads the Build Summary test fraction" {
    const counts = parseTestCounts("Build Summary: 12/14 steps succeeded (1 failed); 3886/3895 tests passed (9 failed)\n").?;
    try std.testing.expectEqual(@as(usize, 3886), counts.passed);
    try std.testing.expectEqual(@as(usize, 3895), counts.total);
    try std.testing.expectEqual(@as(usize, 0), counts.skipped);
    try std.testing.expectEqual(@as(?TestCounts, null), parseTestCounts("no summary\n"));
}

test "parseTestCounts reads the skipped count from the Build Summary" {
    const only_skips = parseTestCounts("Build Summary: 9/9 steps succeeded; 1535/1538 tests passed (3 skipped)\n").?;
    try std.testing.expectEqual(@as(usize, 1535), only_skips.passed);
    try std.testing.expectEqual(@as(usize, 1538), only_skips.total);
    try std.testing.expectEqual(@as(usize, 3), only_skips.skipped);

    const skips_and_failure = parseTestCounts("Build Summary: 9/10 steps succeeded (1 failed); 1530/1538 tests passed (2 skipped, 6 failed)\n").?;
    try std.testing.expectEqual(@as(usize, 1530), skips_and_failure.passed);
    try std.testing.expectEqual(@as(usize, 1538), skips_and_failure.total);
    try std.testing.expectEqual(@as(usize, 2), skips_and_failure.skipped);

    const failure_only = parseTestCounts("Build Summary: 9/10 steps succeeded (1 failed); 1532/1538 tests passed (6 failed)\n").?;
    try std.testing.expectEqual(@as(usize, 0), failure_only.skipped);
}

test "parseFailedTests reads a test-cli failure whose test name holds a colon" {
    const output =
        "test-cli: FAIL [12/785] build_command.test.a handler that does not always return is not accepted: TestUnexpectedResult\n" ++
        "test-cli: FAIL [13/785] build_command.test.rejects: a missing entry: FileNotFound\n" ++
        "test-cli: done 782 passed; 1 skipped; 2 failed; 0 leaked; 0 logged errors\n";
    const names = try parseFailedTests(std.testing.allocator, output);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("build_command.test.a handler that does not always return is not accepted", names[0]);
    try std.testing.expectEqualStrings("build_command.test.rejects: a missing entry", names[1]);
}

test "parseCliCounts reads the test-cli done line" {
    const counts = parseCliCounts("test-cli: done 784 passed; 1 skipped; 0 failed; 0 leaked; 0 logged errors\n").?;
    try std.testing.expectEqual(@as(usize, 784), counts.passed);
    try std.testing.expectEqual(@as(usize, 1), counts.skipped);
    try std.testing.expectEqual(@as(usize, 0), counts.failed);
    try std.testing.expectEqual(@as(usize, 0), counts.leaked);
    try std.testing.expectEqual(@as(usize, 0), counts.logged_errors);

    const dirty = parseCliCounts("test-cli: done 780 passed; 0 skipped; 2 failed; 1 leaked; 3 logged errors\n").?;
    try std.testing.expectEqual(@as(usize, 2), dirty.failed);
    try std.testing.expectEqual(@as(usize, 1), dirty.leaked);
    try std.testing.expectEqual(@as(usize, 3), dirty.logged_errors);
}

test "parseCliCounts returns null when the step printed no done line" {
    try std.testing.expectEqual(@as(?CliCounts, null), parseCliCounts("Build Summary: 3/3 steps succeeded; 10/10 tests passed\n"));
    try std.testing.expectEqual(@as(?CliCounts, null), parseCliCounts("test-cli: done 5 passed\n"));
}

test "combined output gives the summed counts and every failed name" {
    const output =
        "error: 'runtime_http.test.the egress allowlist is case-insensitive on the host' failed:\n" ++
        "test-cli: FAIL [12/785] build_command.test.a handler that does not always return is not accepted: TestUnexpectedResult\n" ++
        "test-cli: done 783 passed; 1 skipped; 1 failed; 0 leaked; 0 logged errors\n" ++
        "Build Summary: 9/11 steps succeeded (2 failed); 1534/1538 tests passed (3 skipped, 1 failed)\n";
    const names = try parseFailedTests(std.testing.allocator, output);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("runtime_http.test.the egress allowlist is case-insensitive on the host", names[0]);
    try std.testing.expectEqualStrings("build_command.test.a handler that does not always return is not accepted", names[1]);

    const merged = addCliCounts(parseTestCounts(output).?, parseCliCounts(output).?);
    try std.testing.expectEqual(@as(usize, 2317), merged.passed);
    try std.testing.expectEqual(@as(usize, 2323), merged.total);
    try std.testing.expectEqual(@as(usize, 4), merged.skipped);
}

test "freshCache returns a sentinel-terminated path that frees cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    const cache_path = try freshCache(std.testing.allocator, std.testing.io, tmp_path, "row-cache");
    defer std.testing.allocator.free(cache_path);
    try std.testing.expect(std.mem.endsWith(u8, cache_path, "row-cache"));
}

const test_limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } };

/// The child writes its pid to `pid` in its working directory. After the run,
/// that process must be gone: killed and reaped, not left running or a zombie.
fn expectChildGone(dir: std.Io.Dir) !void {
    var buf: [32]u8 = undefined;
    const text = try dir.readFile(std.testing.io, "pid", &buf);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

test "runBounded ends a child with periodic output at the limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const started = std.Io.Clock.awake.now(io);
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo $$ > pid; while :; do echo x; sleep 0.05; done" };
    try std.testing.expectError(error.Timeout, runBounded(std.testing.allocator, io, argv, .{ .dir = tmp.dir }, test_limit));
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try expectChildGone(tmp.dir);
}

test "runBounded ends a child that closes its streams before it exits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const started = std.Io.Clock.awake.now(io);
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo $$ > pid; exec >&- 2>&-; exec sleep 30" };
    try std.testing.expectError(error.Timeout, runBounded(std.testing.allocator, io, argv, .{ .dir = tmp.dir }, test_limit));
    try std.testing.expect(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 2000);
    try expectChildGone(tmp.dir);
}

test "runBounded returns the output and status of a child that ends in time" {
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" };
    const result = try runBounded(std.testing.allocator, std.testing.io, argv, .inherit, test_limit);
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqualStrings("out\n", result.stdout);
    try std.testing.expectEqualStrings("err\n", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, result.term);
}
