//! Evaluation boundary test. Walks `packages/pi/src/` at test time and fails
//! if a `.zig` file outside `packages/pi/src/eval/` imports a file inside it,
//! so shipped pi code cannot come to depend on the evaluation harness.
//!
//! The scan reads each import through `std.zig.Tokenizer`, so a comment or a
//! string that mentions an import does not count. It resolves each import
//! against the directory of the importing file. A permitted entry that matches
//! no import fails the test as stale.
//!
//! This test runs with cwd = project root (standard for `zig build test`).

const std = @import("std");

const scan_root = "packages/pi/src";
const eval_prefix = "/packages/pi/src/eval/";

/// One importer that may reach into `eval/`. An empty `target` permits every
/// import into `eval/` from that file; a non-empty `target` permits one file.
const Permitted = struct {
    importer: []const u8,
    target: []const u8,
    reason: []const u8,
};

const permitted = [_]Permitted{
    .{ .importer = "packages/pi/src/tests.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/cassette_tests.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/simulator_tests.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/recorder_smoke_tests.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/standin_tests.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/mlx_e2e_test.zig", .target = "", .reason = "test root: a module root must stay in src/ and only imports the harness" },
    .{ .importer = "packages/pi/src/repl.zig", .target = "packages/pi/src/eval/expert_codegen_eval.zig", .reason = "repl card tests run the installed zttp binary through locateZttpBinary" },
};

// Measured on 2026-12-22 with `find packages/pi/src -name '*.zig'`.
const min_files_outside_eval = 102;
const min_files_inside_eval = 27;

const testing = std.testing;

test "eval boundary: no pi code outside src/eval imports a file inside it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    // A missing scan root fails the test: a scan that finds nothing to read
    // would pass without checking any file.
    var root = try std.Io.Dir.cwd().openDir(io, scan_root, .{ .iterate = true });
    defer root.close(io);

    var walker = try root.walk(arena);
    defer walker.deinit();

    var used: [permitted.len]bool = @splat(false);
    var violations: usize = 0;
    var files_outside: usize = 0;
    var files_inside: usize = 0;

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

        if (std.mem.startsWith(u8, entry.path, "eval/")) {
            files_inside += 1;
            continue;
        }
        files_outside += 1;

        const full_path = try std.fs.path.join(arena, &.{ scan_root, entry.path });
        const source = try root.readFileAlloc(io, entry.path, arena, .unlimited);

        var literals: std.ArrayList([]const u8) = .empty;
        try importLiterals(arena, source, &literals);

        for (literals.items) |literal| {
            const resolved = try resolveImport(arena, full_path, literal) orelse continue;
            if (!std.mem.startsWith(u8, resolved, eval_prefix)) continue;
            if (markPermitted(&used, full_path, resolved[1..])) continue;

            std.debug.print(
                "\n[eval-boundary] {s} imports \"{s}\" from src/eval/\n",
                .{ full_path, literal },
            );
            violations += 1;
        }
    }

    for (permitted, used) |entry, was_used| {
        if (was_used) continue;
        std.debug.print(
            "\n[eval-boundary] stale permitted entry: {s} -> \"{s}\" matches no import\n",
            .{ entry.importer, entry.target },
        );
        violations += 1;
    }

    try testing.expect(files_outside >= min_files_outside_eval);
    try testing.expect(files_inside >= min_files_inside_eval);
    try testing.expectEqual(@as(usize, 0), violations);
}

test "eval boundary: the scanner ignores a comment and a string that mention an import" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\// const a = @import("eval/in_comment.zig");
        \\const b = "@import(\"eval/in_string.zig\")";
        \\const c = @import("eval/real.zig");
        \\const d = @import("std");
        \\
    ;
    var literals: std.ArrayList([]const u8) = .empty;
    try importLiterals(arena, source, &literals);

    try testing.expectEqual(@as(usize, 2), literals.items.len);
    try testing.expectEqualStrings("eval/real.zig", literals.items[0]);
    try testing.expectEqualStrings("std", literals.items[1]);
}

test "eval boundary: an import resolves against the directory of the importer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { importer: []const u8, literal: []const u8, expected: ?[]const u8 }{
        .{ .importer = "packages/pi/src/loop.zig", .literal = "eval/a.zig", .expected = "/packages/pi/src/eval/a.zig" },
        .{ .importer = "packages/pi/src/tools/x.zig", .literal = "../eval/a.zig", .expected = "/packages/pi/src/eval/a.zig" },
        .{ .importer = "packages/pi/src/tools/x.zig", .literal = "../registry/r.zig", .expected = "/packages/pi/src/registry/r.zig" },
        .{ .importer = "packages/pi/src/loop.zig", .literal = "std", .expected = null },
    };
    for (cases) |case| {
        const resolved = try resolveImport(arena, case.importer, case.literal);
        if (case.expected) |expected| {
            try testing.expectEqualStrings(expected, resolved orelse return error.TestUnexpectedResult);
        } else {
            try testing.expect(resolved == null);
        }
    }
}

/// Marks each entry that permits this import as used. Returns whether any
/// entry permits it.
fn markPermitted(used: *[permitted.len]bool, importer: []const u8, target: []const u8) bool {
    var allowed = false;
    for (permitted, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.importer, importer)) continue;
        if (entry.target.len != 0 and !std.mem.eql(u8, entry.target, target)) continue;
        used[i] = true;
        allowed = true;
    }
    return allowed;
}

/// Resolves an `@import` string against the directory of `importer`. Returns
/// null for a literal that does not end in `.zig` (a module name such as
/// "std"). The result is rooted at "/" so it does not depend on the cwd.
fn resolveImport(arena: std.mem.Allocator, importer: []const u8, literal: []const u8) !?[]const u8 {
    if (!std.mem.endsWith(u8, literal, ".zig")) return null;
    const dir = std.fs.path.dirname(importer) orelse "";
    return try std.fs.path.resolveAllocPosix(arena, &.{ "/", dir, literal });
}

/// Appends the string literal of each `@import("...")` in `source`, without
/// the quotes. Tokens only: a comment or a string never matches.
fn importLiterals(arena: std.mem.Allocator, source: []const u8, out: *std.ArrayList([]const u8)) !void {
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var tokenizer = std.zig.Tokenizer.init(source_z);
    while (true) {
        const first = tokenizer.next();
        if (first.tag == .eof) return;
        if (first.tag != .builtin) continue;
        if (!std.mem.eql(u8, source_z[first.loc.start..first.loc.end], "@import")) continue;
        if (tokenizer.next().tag != .l_paren) continue;
        const arg = tokenizer.next();
        if (arg.tag != .string_literal) continue;
        try out.append(arena, source_z[arg.loc.start + 1 .. arg.loc.end - 1]);
    }
}
