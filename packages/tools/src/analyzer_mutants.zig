//! Runs the committed mutation probes against the analyzer test suites.
//!
//! `packages/zts` has build roots with build-time imports, so one package copy
//! and `zig test` cannot build it. This runner copies the tracked repository
//! files once, applies one substitution at a time in the copy, runs the table's
//! `zig build` steps there, and reads the failed test names from the output.
//! A row is killed only when every name in its `killed_by` list failed.
//!
//! The copy stays in place for the whole run and each row restores its file.
//! Rows run one at a time. Each build gets a fresh Zig cache: a reused cache
//! gave stale verdicts in the proof-checker runner, and a cached step runs no
//! test, so the unmutated build could not show its test count. A row
//! recompiles the analyzers in any case, so a warm cache saves no time.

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
};

// Read at run time, not @import-ed, for the reason recorded in proof_checker_mutants.zig.
const open_prefix = "OPEN:";
const output_limit: std.Io.Limit = .limited(64 * 1024 * 1024);
const run_timeout_seconds: i64 = 900;
const run_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(run_timeout_seconds), .clock = .awake } };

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
    match_count: usize = 0,
    failed_count: usize = 0,
    seconds: u64 = 0,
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

    const copy_path = try std.fs.path.join(allocator, &.{ temp_path, "repo" });
    defer allocator.free(copy_path);
    const copied = copyTrackedFiles(allocator, io, repo_path, copy_path) catch |err| {
        std.debug.print("analyzer mutants: could not copy the tracked files: {s}\n", .{@errorName(err)});
        return error.GateFailed;
    };
    std.debug.print("analyzer mutants: copied {d} tracked files\n", .{copied});

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, zig_exe);
    try argv.append(allocator, "build");
    for (table.steps) |step| try argv.append(allocator, step);
    try argv.append(allocator, "--cache-dir");

    const floor_cache = try freshCache(allocator, io, temp_path, "cache-floor");
    defer allocator.free(floor_cache);
    const floor_ok = runFloor(allocator, io, argv.items, floor_cache, copy_path, table.minimum_tests) catch |err| {
        std.debug.print("analyzer mutants: floor could not run: {s}\n", .{@errorName(err)});
        return error.GateFailed;
    };
    try std.Io.Dir.cwd().deleteTree(io, floor_cache);
    if (!floor_ok) return error.GateFailed;

    const results = try allocator.alloc(Result, table.rows.len);
    defer allocator.free(results);
    @memset(results, .{});
    defer for (results) |result| allocator.free(result.detail);

    for (table.rows, results, 0..) |mutant, *result, index| {
        std.debug.print("analyzer mutants: row {d}/{d} {s}\n", .{ index + 1, table.rows.len, mutant.id });
        const start = std.Io.Clock.awake.now(io);
        const row_cache = try freshCache(allocator, io, temp_path, mutant.id);
        defer allocator.free(row_cache);
        result.* = runMutant(allocator, io, argv.items, row_cache, copy_path, mutant) catch |err| .{
            .outcome = .harness_error,
            .detail = allocator.dupe(u8, @errorName(err)) catch &.{},
        };
        result.seconds = @intCast(@divTrunc(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), std.time.ns_per_s));
        try std.Io.Dir.cwd().deleteTree(io, row_cache);
    }

    if (printReport(table.rows, results)) return error.GateFailed;
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: analyzer-mutants <zig-exe> <repository-root> <mutant-table.zon>\n", .{});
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
    try std.Io.Dir.cwd().createDirPath(io, path);
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator);
}

/// Copies the files that `git ls-files` lists. A listed file that the working
/// tree deleted is skipped.
fn copyTrackedFiles(allocator: std.mem.Allocator, io: std.Io, repo_path: []const u8, copy_path: []const u8) !usize {
    const listing = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "ls-files", "-z" },
        .cwd = .{ .path = repo_path },
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
    });
    defer allocator.free(listing.stdout);
    defer allocator.free(listing.stderr);
    if (!termSucceeded(listing.term)) return error.GitListFailed;

    try std.Io.Dir.cwd().createDirPath(io, copy_path);
    var source = try std.Io.Dir.cwd().openDir(io, repo_path, .{});
    defer source.close(io);
    var dest = try std.Io.Dir.cwd().openDir(io, copy_path, .{});
    defer dest.close(io);

    var copied: usize = 0;
    var names = std.mem.splitScalar(u8, listing.stdout, 0);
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
) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, base_argv);
    try argv.appendSlice(allocator, &.{ cache_path, "--summary", "all" });

    const baseline = std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = copy_path },
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
        .timeout = run_timeout,
    }) catch |err| {
        std.debug.print("analyzer mutants: unmutated build failed to run: {s}\n", .{@errorName(err)});
        return false;
    };
    defer allocator.free(baseline.stdout);
    defer allocator.free(baseline.stderr);

    if (!termSucceeded(baseline.term)) {
        std.debug.print("analyzer mutants: unmutated build failed\n{s}{s}\n", .{ tail(baseline.stdout), tail(baseline.stderr) });
        return false;
    }
    const counts = parseTestCounts(baseline.stderr) orelse parseTestCounts(baseline.stdout) orelse {
        std.debug.print("analyzer mutants: floor failed: the unmutated build reported no test count\n", .{});
        return false;
    };
    if (counts.passed != counts.total or counts.total < minimum_tests) {
        std.debug.print(
            "analyzer mutants: floor failed: {d} of {d} tests passed, required {d} tests, all passing\n",
            .{ counts.passed, counts.total, minimum_tests },
        );
        return false;
    }
    std.debug.print("analyzer mutants: floor passed ({d} tests, required {d})\n", .{ counts.total, minimum_tests });
    return true;
}

const TestCounts = struct { passed: usize, total: usize };

/// Reads `P/T tests passed` from the last Build Summary line.
fn parseTestCounts(output: []const u8) ?TestCounts {
    const suffix_at = std.mem.findLast(u8, output, " tests passed") orelse return null;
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
    };
}

/// Collects each name from a line of the form `error: '<name>' failed:`.
fn parseFailedTests(allocator: std.mem.Allocator, output: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    const head = "error: '";
    const foot = "' failed:";
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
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
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = changed });
    defer std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = source }) catch |err| {
        std.debug.print("analyzer mutants: could not restore {s}: {s}\n", .{ mutant.file, @errorName(err) });
    };

    const run_result = std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = copy_path },
        .stdout_limit = output_limit,
        .stderr_limit = output_limit,
        .timeout = run_timeout,
    }) catch |err| switch (err) {
        error.Timeout => return .{ .outcome = .timeout },
        else => return .{
            .outcome = .harness_error,
            .detail = try allocator.dupe(u8, @errorName(err)),
        },
    };
    defer allocator.free(run_result.stdout);
    defer allocator.free(run_result.stderr);
    if (termSucceeded(run_result.term)) return .{ .outcome = .survived };

    const failed = try parseFailedTests(allocator, run_result.stderr);
    defer allocator.free(failed);
    if (failed.len == 0) {
        return .{
            .outcome = .no_compile,
            .detail = try allocator.print("{s}{s}", .{ tail(run_result.stdout), tail(run_result.stderr) }),
        };
    }

    var missing: std.ArrayList(u8) = .empty;
    defer missing.deinit(allocator);
    for (mutant.killed_by) |name| {
        if (contains(failed, name)) continue;
        try missing.appendSlice(allocator, "\n    did not fail: ");
        try missing.appendSlice(allocator, name);
    }
    if (missing.items.len == 0) return .{ .outcome = .killed, .failed_count = failed.len };
    for (failed) |name| {
        try missing.appendSlice(allocator, "\n    failed: ");
        try missing.appendSlice(allocator, name);
    }
    return .{
        .outcome = .unmatched,
        .failed_count = failed.len,
        .detail = try allocator.dupe(u8, missing.items),
    };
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
    try std.testing.expectEqual(@as(?TestCounts, null), parseTestCounts("no summary\n"));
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
