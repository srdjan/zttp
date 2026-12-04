//! Canonical-owners gate: one file owns each fact, and no other file repeats its code.
//!
//! `scripts/canonical-owners.allow` holds two kinds of row, with fields separated by one TAB.
//! A `rule` row names a rule id, the owner file, and a needle. The needle is an exact piece
//! of source text that marks an implementation. It runs to the end of the line and is not
//! trimmed. A `copy` row names a rule id, a file, and the reason that the file keeps its own
//! copy. A line that starts with `#` is a comment, and a blank line is ignored.
//!
//! The gate reads every tracked `.zig` file and fails in these cases, each with a message that
//! names the rule, the path, and the fix:
//!   1. The owner of a rule does not exist or does not hold the needle. The rule checks nothing.
//!   2. A file other than the owner holds the needle and has no `copy` row.
//!   3. A `copy` row names a file that does not hold the needle. The row is stale.
//!   4. The manifest is malformed. The message names the line number.
//!   5. The manifest holds fewer rules than `min_rules`, or the listing holds fewer tracked
//!      files than `min_files`.
//!
//! A new rule is one manifest row and needs no Zig edit.
//!
//! Subcommand `canonical-owners` of `zts-graph-gate`.

const std = @import("std");

const manifest_path = "scripts/canonical-owners.allow";
/// The first round of rules has three. Fewer means the manifest is empty or damaged.
const min_rules = 3;
/// The tree holds several hundred tracked Zig files. Fewer means the listing read nothing.
const min_files = 300;

pub const Floors = struct { rules: usize, files: usize };
pub const default_floors: Floors = .{ .rules = min_rules, .files = min_files };

/// Where the gate reads its file listing and file bodies. The real one asks Git and the
/// file system. The tests answer from memory.
pub const Source = struct {
    ctx: *anyopaque,
    /// Tracked `.zig` paths, as `git ls-files -z -- '*.zig'` lists them.
    list: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8,
    read: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) anyerror![]const u8,
};

pub const Outcome = union(enum) {
    pass: struct { rules: usize, copies: usize, files: usize },
    /// The complete diagnostic text, newline terminated, for stderr.
    fail: []const u8,
};

fn failf(arena: std.mem.Allocator, comptime format: []const u8, args: anytype) !Outcome {
    return .{ .fail = try std.fmt.allocPrint(arena, format, args) };
}

const Rule = struct { id: []const u8, owner: []const u8, needle: []const u8 };
const Copy = struct { rule: []const u8, path: []const u8, used: bool = false };
const Manifest = struct { rules: []const Rule, copies: []Copy };
const Parsed = union(enum) { ok: Manifest, bad: []const u8 };

fn badLine(arena: std.mem.Allocator, line_number: usize, comptime format: []const u8, args: anytype) !Parsed {
    const what = try std.fmt.allocPrint(arena, format, args);
    return .{ .bad = try std.fmt.allocPrint(arena, "canonical owners: {s} line {d}: {s}\n", .{ manifest_path, line_number, what }) };
}

fn findRule(rules: []const Rule, id: []const u8) ?Rule {
    for (rules) |rule| if (std.mem.eql(u8, rule.id, id)) return rule;
    return null;
}

fn findCopy(copies: []Copy, id: []const u8, path: []const u8) ?*Copy {
    for (copies) |*copy| {
        if (std.mem.eql(u8, copy.rule, id) and std.mem.eql(u8, copy.path, path)) return copy;
    }
    return null;
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r\x0b\x0c").len == 0;
}

/// Parse the manifest. A `copy` row may come before the `rule` row that it names, so the
/// copy rows are checked after every row is read.
fn parseManifest(arena: std.mem.Allocator, text: []const u8) !Parsed {
    var rules: std.ArrayList(Rule) = .empty;
    var copies: std.ArrayList(Copy) = .empty;
    var copy_lines: std.ArrayList(usize) = .empty;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_number += 1;
        if (line.len > 0 and line[0] == '#') continue;
        if (isBlank(line)) continue;
        var fields: [4][]const u8 = undefined;
        var count: usize = 0;
        var pieces = std.mem.splitScalar(u8, line, '\t');
        while (pieces.next()) |piece| {
            if (count < fields.len) fields[count] = piece;
            count += 1;
        }
        const is_rule = std.mem.eql(u8, fields[0], "rule");
        const is_copy = std.mem.eql(u8, fields[0], "copy");
        if (!is_rule and !is_copy) return badLine(arena, line_number, "unknown row kind \"{s}\"; use rule or copy", .{fields[0]});
        if (count != fields.len) return badLine(arena, line_number, "wrong field count: expected 4, found {d}", .{count});
        if (fields[1].len == 0) return badLine(arena, line_number, "empty rule id", .{});
        if (fields[2].len == 0) return badLine(arena, line_number, "empty {s}", .{if (is_rule) "owner path" else "path"});
        if (fields[3].len == 0) return badLine(arena, line_number, "empty {s}", .{if (is_rule) "needle" else "reason"});
        if (is_rule) {
            if (findRule(rules.items, fields[1]) != null) return badLine(arena, line_number, "duplicate rule id {s}", .{fields[1]});
            try rules.append(arena, .{ .id = fields[1], .owner = fields[2], .needle = fields[3] });
        } else {
            if (findCopy(copies.items, fields[1], fields[2]) != null) {
                return badLine(arena, line_number, "duplicate copy row for rule {s} and {s}", .{ fields[1], fields[2] });
            }
            try copies.append(arena, .{ .rule = fields[1], .path = fields[2] });
            try copy_lines.append(arena, line_number);
        }
    }
    for (copies.items, copy_lines.items) |copy, copy_line| {
        const rule = findRule(rules.items, copy.rule) orelse
            return badLine(arena, copy_line, "copy row names unknown rule {s}", .{copy.rule});
        if (std.mem.eql(u8, rule.owner, copy.path)) {
            return badLine(arena, copy_line, "copy row names {s}, the owner of rule {s}", .{ copy.path, copy.rule });
        }
    }
    return .{ .ok = .{ .rules = rules.items, .copies = copies.items } };
}

pub fn check(arena: std.mem.Allocator, source: Source, manifest_text: ?[]const u8, floors: Floors) !Outcome {
    const text = manifest_text orelse return failf(arena, "canonical owners: missing {s}\n", .{manifest_path});
    const manifest = switch (try parseManifest(arena, text)) {
        .ok => |parsed| parsed,
        .bad => |message| return .{ .fail = message },
    };
    if (manifest.rules.len < floors.rules) return failf(
        arena,
        "canonical owners: only {d} rule(s) parsed from {s}; the manifest is empty or damaged\n",
        .{ manifest.rules.len, manifest_path },
    );
    const paths = source.list(source.ctx, arena) catch
        return failf(arena, "canonical owners: failed to list tracked Zig files\n", .{});

    var report: std.ArrayList(u8) = .empty;
    // A rule with a broken owner checks nothing, so its files and copy rows are not judged.
    const alive = try arena.alloc(bool, manifest.rules.len);
    for (manifest.rules, alive) |rule, *is_alive| {
        is_alive.* = false;
        const owner_text = source.read(source.ctx, arena, rule.owner) catch |failure| switch (failure) {
            error.FileNotFound => {
                try report.print(arena, "canonical owners: rule {s}: owner {s} does not exist; fix the owner path in {s}\n", .{ rule.id, rule.owner, manifest_path });
                continue;
            },
            else => return failf(arena, "canonical owners: failed to read {s}\n", .{rule.owner}),
        };
        if (std.mem.find(u8, owner_text, rule.needle) == null) {
            try report.print(arena, "canonical owners: rule {s}: owner {s} does not hold the needle; the owner moved or the needle drifted, so the rule checks nothing. Fix the row in {s}\n", .{ rule.id, rule.owner, manifest_path });
            continue;
        }
        is_alive.* = true;
    }

    var scanned: usize = 0;
    for (paths) |path| {
        // A tracked path that is gone from the working tree is skipped, so a cleanup
        // diff cannot turn into a scan failure.
        const body = source.read(source.ctx, arena, path) catch |failure| switch (failure) {
            error.FileNotFound => continue,
            else => return failf(arena, "canonical owners: failed to read {s}\n", .{path}),
        };
        scanned += 1;
        for (manifest.rules, alive) |rule, is_alive| {
            if (!is_alive) continue;
            if (std.mem.eql(u8, rule.owner, path)) continue;
            if (std.mem.find(u8, body, rule.needle) == null) continue;
            if (findCopy(manifest.copies, rule.id, path)) |copy| {
                copy.used = true;
                continue;
            }
            try report.print(arena, "canonical owners: {s} holds a second implementation of {s}; call {s} or add a copy row with the reason to {s}\n", .{ path, rule.id, rule.owner, manifest_path });
        }
    }
    // The floor counts the files that the scan read. A listed path that is gone does not count.
    if (scanned < floors.files) return failf(
        arena,
        "canonical owners: only {d} tracked Zig file(s) read; the listing read nothing\n",
        .{scanned},
    );
    for (manifest.copies) |copy| {
        const index = for (manifest.rules, 0..) |rule, at| {
            if (std.mem.eql(u8, rule.id, copy.rule)) break at;
        } else continue;
        if (!alive[index] or copy.used) continue;
        try report.print(arena, "canonical owners: stale copy row for rule {s}: {s} does not hold the needle; delete the row from {s}\n", .{ copy.rule, copy.path, manifest_path });
    }
    if (report.items.len > 0) return .{ .fail = report.items };
    return .{ .pass = .{ .rules = manifest.rules.len, .copies = manifest.copies.len, .files = scanned } };
}

// ---------------------------------------------------------------------------
// The real source: Git for the listing, the working tree for the bodies.
// ---------------------------------------------------------------------------

const RealSource = struct {
    io: std.Io,

    fn list(ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8 {
        const self: *RealSource = @ptrCast(@alignCast(ctx));
        const result = try std.process.run(arena, self.io, .{
            .argv = &.{ "git", "ls-files", "-z", "--", "*.zig" },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(256 * 1024),
        });
        switch (result.term) {
            .exited => |code| if (code != 0) return error.GitLsFilesFailed,
            else => return error.GitLsFilesFailed,
        }
        var paths: std.ArrayList([]const u8) = .empty;
        var pieces = std.mem.splitScalar(u8, result.stdout, 0);
        while (pieces.next()) |path| {
            if (path.len > 0) try paths.append(arena, path);
        }
        return paths.items;
    }

    fn read(ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        const self: *RealSource = @ptrCast(@alignCast(ctx));
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(16 * 1024 * 1024));
    }
};

/// Run against the working directory. Prints the verdict and returns the exit code.
pub fn run(io: std.Io, allocator: std.mem.Allocator, stdout: *std.Io.Writer) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var real: RealSource = .{ .io = io };
    const source: Source = .{ .ctx = &real, .list = RealSource.list, .read = RealSource.read };
    const manifest_text = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(16 * 1024 * 1024)) catch null;
    switch (try check(arena, source, manifest_text, default_floors)) {
        .pass => |counts| {
            try stdout.print("canonical owners: {d} rule(s), {d} copy row(s), {d} file(s) scanned\n", .{ counts.rules, counts.copies, counts.files });
            return 0;
        },
        .fail => |message| {
            std.debug.print("{s}", .{message});
            return 1;
        },
    }
}

// ---------------------------------------------------------------------------
// Tests: in-memory inputs. The needles are made up, so no real rule matches this file.
// ---------------------------------------------------------------------------

const TestFile = struct { path: []const u8, text: ?[]const u8 = null, read_error: ?anyerror = null };

const TestSource = struct {
    files: []const TestFile,
    list_failure: bool = false,

    fn source(self: *TestSource) Source {
        return .{ .ctx = self, .list = list, .read = read };
    }

    fn list(ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const []const u8 {
        const self: *TestSource = @ptrCast(@alignCast(ctx));
        if (self.list_failure) return error.GitLsFilesFailed;
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.files) |file| try paths.append(arena, file.path);
        return paths.items;
    }

    fn read(ctx: *anyopaque, _: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        const self: *TestSource = @ptrCast(@alignCast(ctx));
        for (self.files) |file| {
            if (!std.mem.eql(u8, file.path, path)) continue;
            if (file.read_error) |failure| return failure;
            return file.text orelse error.FileNotFound;
        }
        return error.FileNotFound;
    }
};

const small_floors: Floors = .{ .rules = 1, .files = 1 };

const owner_a = TestFile{ .path = "src/owner_a.zig", .text = "fn own() void { OWNER_NEEDLE_A }\n" };
const plain = TestFile{ .path = "src/plain.zig", .text = "const x = 1;\n" };
const copy_a = TestFile{ .path = "src/copy_a.zig", .text = "const y = OWNER_NEEDLE_A;\n" };
const rule_a = "rule\talpha\tsrc/owner_a.zig\tOWNER_NEEDLE_A\n";
const copy_row_a = "copy\talpha\tsrc/copy_a.zig\tthe package cannot import the owner\n";

fn expectFail(outcome: Outcome, expected: []const u8) !void {
    switch (outcome) {
        .pass => return error.TestExpectedFailure,
        .fail => |message| try std.testing.expectEqualStrings(expected, message),
    }
}

fn expectPass(outcome: Outcome, rules: usize, copies: usize, files: usize) !void {
    switch (outcome) {
        .pass => |counts| {
            try std.testing.expectEqual(rules, counts.rules);
            try std.testing.expectEqual(copies, counts.copies);
            try std.testing.expectEqual(files, counts.files);
        },
        .fail => |message| {
            std.debug.print("{s}", .{message});
            return error.TestExpectedPass;
        },
    }
}

test "a copy with a row passes and the verdict counts rules, rows, and files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain, copy_a } };
    const manifest = "# why\n\n" ++ rule_a ++ copy_row_a;
    try expectPass(try check(arena, src.source(), manifest, small_floors), 1, 1, 3);
}

test "a file that holds the needle without a row fails and names the rule, the path, and the fix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain, copy_a } };
    try expectFail(
        try check(arena, src.source(), rule_a, small_floors),
        "canonical owners: src/copy_a.zig holds a second implementation of alpha; call src/owner_a.zig or add a copy row with the reason to scripts/canonical-owners.allow\n",
    );
}

test "a copy row whose file does not hold the needle fails as a stale row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain, copy_a } };
    const manifest = rule_a ++ copy_row_a ++ "copy\talpha\tsrc/plain.zig\tleft over\n";
    try expectFail(
        try check(arena, src.source(), manifest, small_floors),
        "canonical owners: stale copy row for rule alpha: src/plain.zig does not hold the needle; delete the row from scripts/canonical-owners.allow\n",
    );
}

test "a copy row for a file that is not tracked is stale" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain } };
    try expectFail(
        try check(arena, src.source(), rule_a ++ copy_row_a, small_floors),
        "canonical owners: stale copy row for rule alpha: src/copy_a.zig does not hold the needle; delete the row from scripts/canonical-owners.allow\n",
    );
}

test "an owner that is missing fails and its rule judges no other file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ plain, copy_a } };
    try expectFail(
        try check(arena, src.source(), rule_a ++ copy_row_a, small_floors),
        "canonical owners: rule alpha: owner src/owner_a.zig does not exist; fix the owner path in scripts/canonical-owners.allow\n",
    );
}

test "an owner that lacks the needle fails because the rule checks nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ .{ .path = "src/owner_a.zig", .text = "fn own() void {}\n" }, plain, copy_a } };
    try expectFail(
        try check(arena, src.source(), rule_a, small_floors),
        "canonical owners: rule alpha: owner src/owner_a.zig does not hold the needle; the owner moved or the needle drifted, so the rule checks nothing. Fix the row in scripts/canonical-owners.allow\n",
    );
}

test "a needle runs to the end of the line with its spaces and quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owner = TestFile{ .path = "src/owner_b.zig", .text = "x = \"OWNER_NEEDLE_B one\"; \n" };
    const near = TestFile{ .path = "src/near.zig", .text = "x = \"OWNER_NEEDLE_B two\";\n" };
    const same = TestFile{ .path = "src/same.zig", .text = "y = \"OWNER_NEEDLE_B one\"; \n" };
    const manifest = "rule\tbeta\tsrc/owner_b.zig\t\"OWNER_NEEDLE_B one\"; \n";
    var src: TestSource = .{ .files = &.{ owner, near, same } };
    try expectFail(
        try check(arena, src.source(), manifest, small_floors),
        "canonical owners: src/same.zig holds a second implementation of beta; call src/owner_b.zig or add a copy row with the reason to scripts/canonical-owners.allow\n",
    );
}

test "a malformed manifest fails with the line number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain } };
    const cases = [_]struct { manifest: []const u8, expected: []const u8 }{
        .{ .manifest = "# c\nallow\talpha\tx\ty\n", .expected = "canonical owners: scripts/canonical-owners.allow line 2: unknown row kind \"allow\"; use rule or copy\n" },
        .{ .manifest = "rule\talpha\tsrc/owner_a.zig\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: wrong field count: expected 4, found 3\n" },
        .{ .manifest = "rule\talpha\tsrc/owner_a.zig\tn\textra\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: wrong field count: expected 4, found 5\n" },
        .{ .manifest = "rule\talpha\tsrc/owner_a.zig\t\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: empty needle\n" },
        .{ .manifest = rule_a ++ "copy\talpha\tsrc/copy_a.zig\t\n", .expected = "canonical owners: scripts/canonical-owners.allow line 2: empty reason\n" },
        .{ .manifest = "rule\t\tsrc/owner_a.zig\tn\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: empty rule id\n" },
        .{ .manifest = "rule\talpha\t\tn\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: empty owner path\n" },
        .{ .manifest = rule_a ++ "copy\talpha\t\tr\n", .expected = "canonical owners: scripts/canonical-owners.allow line 2: empty path\n" },
        .{ .manifest = "copy\tmissing\tsrc/copy_a.zig\tr\n", .expected = "canonical owners: scripts/canonical-owners.allow line 1: copy row names unknown rule missing\n" },
        .{ .manifest = rule_a ++ "rule\talpha\tsrc/other.zig\tn\n", .expected = "canonical owners: scripts/canonical-owners.allow line 2: duplicate rule id alpha\n" },
        .{ .manifest = rule_a ++ copy_row_a ++ copy_row_a, .expected = "canonical owners: scripts/canonical-owners.allow line 3: duplicate copy row for rule alpha and src/copy_a.zig\n" },
        .{ .manifest = rule_a ++ "copy\talpha\tsrc/owner_a.zig\tr\n", .expected = "canonical owners: scripts/canonical-owners.allow line 2: copy row names src/owner_a.zig, the owner of rule alpha\n" },
    };
    for (cases) |case| try expectFail(try check(arena, src.source(), case.manifest, small_floors), case.expected);
}

test "a copy row may come before its rule row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain, copy_a } };
    try expectPass(try check(arena, src.source(), copy_row_a ++ rule_a, small_floors), 1, 1, 3);
}

test "too few rules or too few files fails the floor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain } };
    try expectFail(
        try check(arena, src.source(), rule_a, default_floors),
        "canonical owners: only 1 rule(s) parsed from scripts/canonical-owners.allow; the manifest is empty or damaged\n",
    );
    const three = rule_a ++ "rule\tbeta\tsrc/owner_a.zig\tOWNER_NEEDLE_A\n" ++ "rule\tgamma\tsrc/owner_a.zig\tOWNER_NEEDLE_A\n";
    try expectFail(
        try check(arena, src.source(), three, default_floors),
        "canonical owners: only 2 tracked Zig file(s) read; the listing read nothing\n",
    );
}

test "the floors are the documented constants" {
    try std.testing.expectEqual(@as(usize, 3), default_floors.rules);
    try std.testing.expectEqual(@as(usize, 300), default_floors.files);
}

test "a missing manifest, a listing failure, and a read failure fail by name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain } };
    try expectFail(try check(arena, src.source(), null, small_floors), "canonical owners: missing scripts/canonical-owners.allow\n");
    var broken_list: TestSource = .{ .files = &.{ owner_a, plain }, .list_failure = true };
    try expectFail(try check(arena, broken_list.source(), rule_a, small_floors), "canonical owners: failed to list tracked Zig files\n");
    var denied: TestSource = .{ .files = &.{ owner_a, .{ .path = "src/denied.zig", .read_error = error.AccessDenied } } };
    try expectFail(try check(arena, denied.source(), rule_a, small_floors), "canonical owners: failed to read src/denied.zig\n");
}

test "a tracked file that is gone from the working tree is skipped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var src: TestSource = .{ .files = &.{ owner_a, plain, .{ .path = "src/gone.zig", .read_error = error.FileNotFound } } };
    try expectPass(try check(arena, src.source(), rule_a, small_floors), 1, 0, 2);
}

test "two rules judge each file separately" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owner_c = TestFile{ .path = "src/owner_c.zig", .text = "OWNER_NEEDLE_C\n" };
    const both = TestFile{ .path = "src/both.zig", .text = "OWNER_NEEDLE_A OWNER_NEEDLE_C\n" };
    var src: TestSource = .{ .files = &.{ owner_a, owner_c, both } };
    const manifest = rule_a ++ "rule\tgamma\tsrc/owner_c.zig\tOWNER_NEEDLE_C\n" ++ "copy\tgamma\tsrc/both.zig\tkeeps its own C\n";
    try expectFail(
        try check(arena, src.source(), manifest, small_floors),
        "canonical owners: src/both.zig holds a second implementation of alpha; call src/owner_a.zig or add a copy row with the reason to scripts/canonical-owners.allow\n",
    );
}

test "the file floor counts the files that the gate read, not the files listed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gone_a = TestFile{ .path = "src/gone_a.zig", .read_error = error.FileNotFound };
    const gone_b = TestFile{ .path = "src/gone_b.zig", .read_error = error.FileNotFound };
    var src: TestSource = .{ .files = &.{ owner_a, gone_a, gone_b } };
    try expectFail(
        try check(arena, src.source(), rule_a, .{ .rules = 1, .files = 3 }),
        "canonical owners: only 1 tracked Zig file(s) read; the listing read nothing\n",
    );
}
