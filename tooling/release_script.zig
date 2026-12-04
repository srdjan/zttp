//! The one checker for the text of `scripts/release.sh`.
//!
//! `repo-gate release-workflow` and the release passport both call it. The
//! checks are text rules over logical lines. They do not parse shell quoting.

const std = @import("std");

pub const ReleaseFailure = error{
    MissingHostVerify,
    MissingContainerVerify,
    InvalidBenchmarkStepCount,
    BenchmarkMustBeAdvisory,
    MissingSmokeGettingStarted,
    MissingReleaseCheck,
    MissingReleaseTarget,
    IntelMacosTarget,
    ReleaseNotDraft,
    MissingNotesRender,
    NotesFileMissing,
};

pub fn releaseMessage(failure: ReleaseFailure) []const u8 {
    return switch (failure) {
        error.MissingHostVerify => "release script: missing a `bash scripts/verify.sh --release` host gate",
        error.MissingContainerVerify => "release script: missing a `container run --arch arm64` line that runs `scripts/verify.sh --release`; Rosetta cannot run the gate",
        error.InvalidBenchmarkStepCount => "release script: expected exactly one bash scripts/verify.sh --release-route bench-check line",
        error.BenchmarkMustBeAdvisory => "release script: machine-local bench-check must be advisory (`||`)",
        error.MissingSmokeGettingStarted => "release script: missing `bash scripts/verify.sh --release-route smoke-getting-started`",
        error.MissingReleaseCheck => "release script: missing `bash scripts/verify.sh --release-route release-check`",
        error.MissingReleaseTarget => "release script: a release target (x86_64-linux-gnu, aarch64-linux-gnu, aarch64-macos-none) is missing",
        error.IntelMacosTarget => "release script: x86_64-macos-none must not be built; no Intel macOS binary is published",
        error.ReleaseNotDraft => "release script: every `gh release create` must create a draft (`--draft`)",
        error.MissingNotesRender => "release script: missing `sh scripts/render-release-notes.sh \"$tag\"`; the release notes come from CHANGELOG.md",
        error.NotesFileMissing => "release script: every `gh release create` must pass `--notes-file`",
    };
}

/// Join backslash-continued physical lines into logical lines and drop
/// comments, so a rule cannot be satisfied by text the shell never runs. A line
/// whose first non-space character is `#` is a comment, including inside a
/// continuation (the shell ends the logical line at the comment). A trailing
/// comment after a command is not stripped: the rules below are text checks and
/// do not parse shell quoting.
fn normalizeScript(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error![]const []const u8 {
    var logical: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (logical.items) |line| allocator.free(line);
        logical.deinit(allocator);
    }
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var physical = std.mem.splitScalar(u8, source, '\n');
    while (physical.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const is_comment = std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "#");
        const continues = !is_comment and std.mem.endsWith(u8, line, "\\");
        if (!is_comment) {
            const text = if (continues) line[0 .. line.len - 1] else line;
            try current.appendSlice(allocator, text);
            if (continues) try current.append(allocator, ' ');
        }
        if (continues) continue;
        if (current.items.len != 0) {
            const owned = try allocator.dupe(u8, current.items);
            errdefer allocator.free(owned);
            try logical.append(allocator, owned);
            current.clearRetainingCapacity();
        }
    }
    if (current.items.len != 0) {
        const owned = try allocator.dupe(u8, current.items);
        errdefer allocator.free(owned);
        try logical.append(allocator, owned);
    }
    return logical.toOwnedSlice(allocator);
}

fn anyLineContains(lines: []const []const u8, needle: []const u8) bool {
    for (lines) |line| {
        if (std.mem.find(u8, line, needle) != null) return true;
    }
    return false;
}

/// True when `line` starts with `command` and the command ends there: at the
/// end of the line or before a space. `release-check-disabled` is not `release-check`.
fn commandStarts(line: []const u8, command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, trimmed, command)) return false;
    return trimmed.len == command.len or trimmed[command.len] == ' ';
}

fn anyCommandStarts(lines: []const []const u8, command: []const u8) bool {
    for (lines) |line| if (commandStarts(line, command)) return true;
    return false;
}

fn validateReleaseLines(lines: []const []const u8) ReleaseFailure!void {
    var host_verify = false;
    var container_verify = false;
    var bench_lines: usize = 0;
    var bench_advisory = false;
    var create_lines: usize = 0;
    var create_drafts: usize = 0;
    var create_notes: usize = 0;
    for (lines) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.eql(u8, trimmed, "bash scripts/verify.sh --release")) host_verify = true;
        if (std.mem.find(u8, line, "container run") != null and
            std.mem.find(u8, line, "--arch arm64") != null and
            std.mem.find(u8, line, "scripts/verify.sh --release") != null) container_verify = true;
        if (commandStarts(trimmed, "bash scripts/verify.sh --release-route bench-check")) {
            bench_lines += 1;
            bench_advisory = std.mem.find(u8, line, "||") != null;
        }
        if (std.mem.startsWith(u8, trimmed, "gh release create")) {
            create_lines += 1;
            if (std.mem.find(u8, line, "--draft") != null) create_drafts += 1;
            if (std.mem.find(u8, line, "--notes-file") != null) create_notes += 1;
        }
    }
    if (!host_verify) return error.MissingHostVerify;
    if (!container_verify) return error.MissingContainerVerify;
    if (bench_lines != 1) return error.InvalidBenchmarkStepCount;
    if (!bench_advisory) return error.BenchmarkMustBeAdvisory;
    if (!anyCommandStarts(lines, "bash scripts/verify.sh --release-route smoke-getting-started")) return error.MissingSmokeGettingStarted;
    if (!anyCommandStarts(lines, "bash scripts/verify.sh --release-route release-check")) return error.MissingReleaseCheck;
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "aarch64-macos-none" }) |target| {
        if (!anyLineContains(lines, target)) return error.MissingReleaseTarget;
    }
    if (anyLineContains(lines, "x86_64-macos-none")) return error.IntelMacosTarget;
    // At least one create line, and no create line without --draft: a script
    // that never creates a release has nothing to publish.
    if (create_lines == 0 or create_drafts != create_lines) return error.ReleaseNotDraft;
    if (!anyCommandStarts(lines, "sh scripts/render-release-notes.sh \"$tag\"")) return error.MissingNotesRender;
    if (create_notes != create_lines) return error.NotesFileMissing;
}

pub fn validateReleaseScript(allocator: std.mem.Allocator, source: []const u8) (ReleaseFailure || std.mem.Allocator.Error)!void {
    const lines = try normalizeScript(allocator, source);
    defer {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }
    try validateReleaseLines(lines);
}

/// The refusal message for `source`, or null when the script passes.
pub fn refusal(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error!?[]const u8 {
    validateReleaseScript(allocator, source) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |release_failure| return releaseMessage(release_failure),
    };
    return null;
}

fn expectReleaseFailure(allocator: std.mem.Allocator, source: []const u8, expected: ReleaseFailure) !void {
    validateReleaseScript(allocator, source) catch |actual| {
        if (actual == expected) return;
        return error.NegativeFixtureChanged;
    };
    return error.NegativeFixturePassed;
}

const container_block =
    \\container run --rm --arch arm64 \
    \\  -v "$repo":/src:ro "$image" \
    \\  bash -c "git clone -q /src /work && cd /work && bash scripts/verify.sh --release"
;

/// The smallest script that satisfies every rule. Each negative case below is
/// this text plus one edit.
const positive_fixture =
    \\#!/usr/bin/env bash
    \\# A comment naming x86_64-macos-none is not a target.
    \\bash scripts/verify.sh --release
    \\bash scripts/verify.sh --release-route smoke-getting-started
    \\bash scripts/verify.sh --release-route bench-check || echo "warning: advisory bench-check missed"
    \\bash scripts/verify.sh --release-route release-check
    \\targets=(
    \\  "x86_64-linux-gnu:linux:x86_64"
    \\  "aarch64-linux-gnu:linux:aarch64"
    \\  "aarch64-macos-none:macos:aarch64"
    \\)
++ "\n" ++ container_block ++ "\n" ++
    \\sh scripts/render-release-notes.sh "$tag" "$notes"
    \\gh release create "$tag" --draft --verify-tag --notes-file "$notes"
;

const NegativeCase = struct {
    name: []const u8,
    from: []const u8,
    to: []const u8,
    expected: ReleaseFailure,
};

const negative_cases = [_]NegativeCase{
    .{ .name = "host verify commented out", .from = "\nbash scripts/verify.sh --release\n", .to = "\n# bash scripts/verify.sh --release\n", .expected = error.MissingHostVerify },
    .{ .name = "host verify absent", .from = "\nbash scripts/verify.sh --release\n", .to = "\n", .expected = error.MissingHostVerify },
    .{ .name = "host verify without the release flag", .from = "\nbash scripts/verify.sh --release\n", .to = "\nbash scripts/verify.sh\n", .expected = error.MissingHostVerify },
    .{ .name = "container verify only in a comment", .from = container_block, .to = "# container run --rm --arch arm64 bash -c \"bash scripts/verify.sh --release\"", .expected = error.MissingContainerVerify },
    .{ .name = "container verify under Rosetta", .from = "--arch arm64", .to = "--arch amd64 --rosetta", .expected = error.MissingContainerVerify },
    .{ .name = "container verify without the release flag", .from = "scripts/verify.sh --release\"", .to = "scripts/verify.sh\"", .expected = error.MissingContainerVerify },
    .{ .name = "benchmark absent", .from = "bash scripts/verify.sh --release-route bench-check || echo \"warning: advisory bench-check missed\"\n", .to = "", .expected = error.InvalidBenchmarkStepCount },
    .{ .name = "benchmark only in a comment", .from = "bash scripts/verify.sh --release-route bench-check ||", .to = "# bash scripts/verify.sh --release-route bench-check ||", .expected = error.InvalidBenchmarkStepCount },
    .{ .name = "benchmark twice", .from = "bash scripts/verify.sh --release-route bench-check || echo \"warning: advisory bench-check missed\"\n", .to = "bash scripts/verify.sh --release-route bench-check || true\nbash scripts/verify.sh --release-route bench-check || true\n", .expected = error.InvalidBenchmarkStepCount },
    .{ .name = "benchmark blocks the release", .from = " || echo \"warning: advisory bench-check missed\"", .to = "", .expected = error.BenchmarkMustBeAdvisory },
    .{ .name = "smoke absent", .from = "bash scripts/verify.sh --release-route smoke-getting-started\n", .to = "", .expected = error.MissingSmokeGettingStarted },
    .{ .name = "smoke only in a retained label", .from = "bash scripts/verify.sh --release-route smoke-getting-started\n", .to = "echo 'bash scripts/verify.sh --release-route smoke-getting-started'\n# bash scripts/verify.sh --release-route smoke-getting-started\n", .expected = error.MissingSmokeGettingStarted },
    .{ .name = "smoke only in a comment", .from = "bash scripts/verify.sh --release-route smoke-getting-started\n", .to = "# bash scripts/verify.sh --release-route smoke-getting-started\n", .expected = error.MissingSmokeGettingStarted },
    .{ .name = "release check absent", .from = "bash scripts/verify.sh --release-route release-check\n", .to = "", .expected = error.MissingReleaseCheck },
    .{ .name = "x86_64 linux target absent", .from = "x86_64-linux-gnu", .to = "x86_64-linux-musl", .expected = error.MissingReleaseTarget },
    .{ .name = "aarch64 linux target absent", .from = "aarch64-linux-gnu", .to = "aarch64-linux-musl", .expected = error.MissingReleaseTarget },
    .{ .name = "aarch64 macos target absent", .from = "aarch64-macos-none", .to = "aarch64-macos-gnu", .expected = error.MissingReleaseTarget },
    .{ .name = "intel macos target added", .from = "  \"aarch64-macos-none:macos:aarch64\"\n", .to = "  \"aarch64-macos-none:macos:aarch64\"\n  \"x86_64-macos-none:macos:x86_64\"\n", .expected = error.IntelMacosTarget },
    .{ .name = "release is not a draft", .from = " --draft", .to = "", .expected = error.ReleaseNotDraft },
    .{ .name = "release never created", .from = "gh release create \"$tag\" --draft --verify-tag", .to = "echo release", .expected = error.ReleaseNotDraft },
    .{ .name = "second create is not a draft", .from = "gh release create \"$tag\" --draft --verify-tag", .to = "gh release create \"$tag\" --draft --verify-tag\ngh release create \"$tag\"", .expected = error.ReleaseNotDraft },
    .{ .name = "release notes are not rendered", .from = "sh scripts/render-release-notes.sh \"$tag\" \"$notes\"\n", .to = "", .expected = error.MissingNotesRender },
    .{ .name = "release notes are not attached", .from = " --notes-file \"$notes\"", .to = "", .expected = error.NotesFileMissing },
    .{ .name = "release check with a suffix", .from = "bash scripts/verify.sh --release-route release-check\n", .to = "bash scripts/verify.sh --release-route release-check-disabled\n", .expected = error.MissingReleaseCheck },
    .{ .name = "smoke with a suffix", .from = "bash scripts/verify.sh --release-route smoke-getting-started\n", .to = "bash scripts/verify.sh --release-route smoke-getting-started-disabled\n", .expected = error.MissingSmokeGettingStarted },
    .{ .name = "benchmark with a suffix", .from = "bash scripts/verify.sh --release-route bench-check ||", .to = "bash scripts/verify.sh --release-route bench-check-disabled ||", .expected = error.InvalidBenchmarkStepCount },
    .{ .name = "release create only inside echo", .from = "gh release create \"$tag\" --draft --verify-tag --notes-file \"$notes\"", .to = "echo 'gh release create \"$tag\" --draft --notes-file \"$notes\"'", .expected = error.ReleaseNotDraft },
};

fn expectNegativeCase(allocator: std.mem.Allocator, case: NegativeCase) !void {
    const mutated = try std.mem.replaceOwned(u8, allocator, positive_fixture, case.from, case.to);
    defer allocator.free(mutated);
    // The edit must change the text, or the case would re-test the positive fixture.
    if (std.mem.eql(u8, mutated, positive_fixture)) {
        std.debug.print("release workflow: negative case '{s}' does not change the fixture\n", .{case.name});
        return error.NegativeFixtureUnchanged;
    }
    expectReleaseFailure(allocator, mutated, case.expected) catch |failure| {
        std.debug.print("release workflow: negative case '{s}' did not produce {s}\n", .{ case.name, @errorName(case.expected) });
        return failure;
    };
}

/// Run the positive fixture and every negative case, and require that every
/// rule has a case. A rule nothing exercises refuses nothing.
pub fn runFixtureCases(allocator: std.mem.Allocator) !void {
    try validateReleaseScript(allocator, positive_fixture);
    for (negative_cases) |case| try expectNegativeCase(allocator, case);
    inline for (@typeInfo(ReleaseFailure).error_set.error_names.?) |member| {
        var covered = false;
        for (negative_cases) |case| {
            if (std.mem.eql(u8, @errorName(case.expected), member)) covered = true;
        }
        if (!covered) {
            std.debug.print("release workflow: rule {s} has no negative case\n", .{member});
            return error.UncoveredReleaseRule;
        }
    }
}

test "release script accepts the positive fixture" {
    try validateReleaseScript(std.testing.allocator, positive_fixture);
}

test "release script ignores a comment that names the Intel macOS target" {
    // The positive fixture already carries one; this adds a second, indented.
    try validateReleaseScript(std.testing.allocator, positive_fixture ++ "\n    # drop x86_64-macos-none\n");
}

test "release script joins a continued line before it applies a rule" {
    // The container rule needs `container run`, the arch, and the verifier on
    // one logical line. The positive fixture spreads them over three physical
    // lines, so it passes only if the continuation join works.
    try validateReleaseScript(std.testing.allocator, positive_fixture);
    const lines = try normalizeScript(std.testing.allocator, container_block);
    defer {
        for (lines) |line| std.testing.allocator.free(line);
        std.testing.allocator.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.len);
}

test "release script comment inside a continuation ends the logical line" {
    const source = "bash scripts/verify.sh --release\n" ++
        "container run --arch arm64 \\\n" ++
        "# scripts/verify.sh --release\n";
    const lines = try normalizeScript(std.testing.allocator, source);
    defer {
        for (lines) |line| std.testing.allocator.free(line);
        std.testing.allocator.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expect(std.mem.find(u8, lines[1], "scripts/verify.sh") == null);
}

test "release script gate refuses the empty script" {
    try expectReleaseFailure(std.testing.allocator, "", error.MissingHostVerify);
}

test "release script refusal names the first failed rule" {
    try std.testing.expectEqualStrings(
        "release script: missing a `bash scripts/verify.sh --release` host gate",
        (try refusal(std.testing.allocator, "")).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), try refusal(std.testing.allocator, positive_fixture));
}

test "release script negative cases preserve each refusal and cover every rule" {
    try runFixtureCases(std.testing.allocator);
}
