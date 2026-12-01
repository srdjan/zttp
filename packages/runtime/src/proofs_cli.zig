//! `zttp proofs` subcommand. `list` and `show <ref>` render the proof
//! ledger using the same card renderer as `zttp deploy`. `show`
//! reconstructs a `DeployReview` over a borrowed historical snapshot.

const std = @import("std");
const zts = @import("zts");
const proof_ledger = @import("proof_ledger.zig");
const review = @import("proofs/review.zig");
const printer_mod = @import("proofs/printer.zig");
const bundle_mod = @import("proofs/bundle.zig");
const pr_gate = @import("proofs/pr_gate.zig");
const shared = @import("cli_shared.zig");

const Subcommand = enum {
    list,
    show,
    diff,
    watch,
    bundle,
    verify,
    gate,
    help,
};

/// Errors that proofs_cli explained on stderr. Callers like dev_cli swallow
/// these so the shell exit is clean.
pub fn isExpectedUserError(err: anyerror) bool {
    return switch (err) {
        error.UnknownSubcommand,
        error.MissingRefArgument,
        error.TooManyArguments,
        error.InvalidRef,
        error.NoEvents,
        error.OutOfRange,
        error.NotFound,
        error.Ambiguous,
        error.MissingArgValue,
        error.UnknownArgument,
        error.MissingContractArg,
        error.MissingOutArg,
        error.InputUnreadable,
        error.ContractMismatch,
        error.SuspiciousPath,
        error.NoBundleJson,
        error.InvalidManifest,
        error.Sha256Mismatch,
        error.MissingComponent,
        error.NotAGitRepo,
        error.BadGitRef,
        error.UnknownFormat,
        => true,
        else => false,
    };
}

pub fn run(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stderr_buf: [1024]u8 = undefined;
    var stdout_writer = printer_mod.FdWriter.init(std.c.STDOUT_FILENO, stdout_buf[0..]);
    var stderr_writer = printer_mod.FdWriter.init(std.c.STDERR_FILENO, stderr_buf[0..]);
    runWith(allocator, argv, &stdout_writer.interface, &stderr_writer.interface) catch |err| {
        // The command's own error wins over a flush failure.
        stdout_writer.interface.flush() catch {};
        stderr_writer.interface.flush() catch {};
        return err;
    };
    stderr_writer.interface.flush() catch {};
    try stdout_writer.interface.flush();
}

/// Tests pass `std.Io.Writer.Allocating` buffers as `stdout`/`stderr` and
/// assert on the captured output.
pub fn runWith(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const sub = parseSubcommand(argv) catch |err| {
        try stderr.writeAll("zttp proofs: unknown subcommand\n\n");
        try writeHelp(stderr);
        return err;
    };

    switch (sub) {
        .help => {
            try writeHelp(stdout);
        },
        .list => try listCommand(allocator, stdout),
        .show => try showCommand(allocator, argv[1..], stdout, stderr),
        .diff => try diffCommand(allocator, argv[1..], stdout, stderr),
        .watch => try watchCommand(allocator, stdout),
        .bundle => try bundleCommand(allocator, argv[1..], stdout, stderr),
        .verify => try verifyCommand(allocator, argv[1..], stdout, stderr),
        .gate => try gateCommand(allocator, argv[1..], stdout, stderr),
    }
}

fn gateCommand(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var opts: pr_gate.Options = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--base")) {
            opts.base = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--head")) {
            opts.head = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--out")) {
            opts.out = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--format")) {
            const value = try shared.takeArg(&i, argv, error.MissingArgValue);
            if (std.mem.eql(u8, value, "md")) {
                opts.format = .md;
            } else if (std.mem.eql(u8, value, "json")) {
                opts.format = .json;
            } else {
                try stderr.writeAll("zttp proofs gate: --format must be md or json\n");
                return error.UnknownFormat;
            }
        } else {
            try stderr.print("zttp proofs gate: unknown argument `{s}`\n", .{arg});
            return error.UnknownArgument;
        }
    }

    const code = try pr_gate.run(allocator, opts, stdout, stderr);
    if (code != 0) {
        stdout.flush() catch {};
        stderr.flush() catch {};
        std.process.exit(code);
    }
}

const bundle_usage =
    \\Usage: zttp proofs bundle --out DIR [--binary PATH] [--contract PATH] [--replay PATH]
    \\
    \\Package a contract, an optional binary, and an optional replay into DIR.
    \\Give --binary or --contract. Without --contract, the binary's embedded
    \\contract is bundled; a --contract file must match it.
    \\
;

fn bundleCommand(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var contract_path: ?[]const u8 = null;
    var binary_path: ?[]const u8 = null;
    var replay_path: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(bundle_usage);
            return;
        } else if (std.mem.eql(u8, arg, "--contract")) {
            contract_path = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--binary")) {
            binary_path = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--replay")) {
            replay_path = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else if (std.mem.eql(u8, arg, "--out")) {
            out_dir = try shared.takeArg(&i, argv, error.MissingArgValue);
        } else {
            try stderr.print("zttp proofs bundle: unknown argument '{s}'\n", .{arg});
            return error.UnknownArgument;
        }
    }

    bundle_mod.writeBundle(allocator, .{
        .contract_path = contract_path orelse "",
        .binary_path = binary_path,
        .replay_path = replay_path,
        .out_dir = out_dir orelse "",
    }, stdout, stderr) catch |err| switch (err) {
        // A damaged artifact already wrote its diagnostic line.
        error.CorruptArtifact => {
            stdout.flush() catch {};
            stderr.flush() catch {};
            std.process.exit(1);
        },
        else => return err,
    };
}

fn verifyCommand(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var bundle_dir: ?[]const u8 = null;
    var require_proof = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--require-proof")) {
            require_proof = true;
            continue;
        }
        if (bundle_dir != null) {
            try stderr.writeAll("zttp proofs verify: usage is `verify <bundle-dir> [--require-proof]`\n");
            return error.MissingArgValue;
        }
        bundle_dir = arg;
    }
    const dir = bundle_dir orelse {
        try stderr.writeAll("zttp proofs verify: usage is `verify <bundle-dir> [--require-proof]`\n");
        return error.MissingArgValue;
    };
    bundle_mod.verify(allocator, dir, require_proof, stdout, stderr) catch |err| {
        // Mismatch and missing-component are diagnostic failures that
        // already wrote a per-component line; exit non-zero so CI fails.
        switch (err) {
            error.Sha256Mismatch,
            error.MissingComponent,
            error.NoComponentsVerified,
            // A certificate that is present and refused, and a bundle asked for
            // proof that carries none, are both non-zero. They print different
            // lines because they are different answers.
            error.ProofRejected,
            error.NoProofToCheck,
            // A bundle component that differs from the artifact payload also
            // wrote its line.
            error.BundleComponentMismatch,
            // A bundled artifact whose framed payload is damaged also wrote
            // its line.
            error.CorruptArtifact,
            => {
                stdout.flush() catch {};
                stderr.flush() catch {};
                std.process.exit(1);
            },
            error.UnsupportedBundleVersion => {
                stdout.flush() catch {};
                stderr.flush() catch {};
                std.process.exit(1);
            },
            error.InvalidManifest => {
                try stderr.writeAll(
                    "zttp proofs verify: bundle.json is structurally invalid; " ++
                        "expected a contract component and optional binary or replay components " ++
                        "with unique relative paths and lowercase sha256 values\n",
                );
                return err;
            },
            else => return err,
        }
    };
}

fn parseSubcommand(argv: []const []const u8) !Subcommand {
    if (argv.len == 0) return .list;
    const first = argv[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) return .help;
    if (std.mem.eql(u8, first, "list")) return .list;
    if (std.mem.eql(u8, first, "show")) return .show;
    if (std.mem.eql(u8, first, "diff")) return .diff;
    if (std.mem.eql(u8, first, "watch")) return .watch;
    if (std.mem.eql(u8, first, "bundle")) return .bundle;
    if (std.mem.eql(u8, first, "verify")) return .verify;
    if (std.mem.eql(u8, first, "gate")) return .gate;
    return error.UnknownSubcommand;
}

fn writeHelp(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\Usage: zttp proofs <subcommand>
        \\
        \\Subcommands:
        \\  list             Print the last 10 ledger entries (newest last).
        \\  show <ref>       Re-render the proof review card from a past entry.
        \\  diff <a> <b>     Render the card for <b> using <a> as the baseline.
        \\                   <a> is typically the older ref, <b> the newer.
        \\  watch            Print existing entries, then tail new ones as they
        \\                   land (Ctrl+C to exit).
        \\  bundle           Package a contract and optional binary or replay.
        \\                   A binary's proof certificate is extracted too.
        \\                   Without --contract, the binary's embedded contract
        \\                   is bundled; a --contract file must match it.
        \\                   Flags: --out DIR [--binary PATH] [--contract PATH]
        \\                          [--replay PATH]
        \\  verify <dir>     Check component integrity, then run artifact proof
        \\                   acceptance when binary and certificate are present.
        \\                   Flags: [--require-proof].
        \\  gate             Compile before/after for every handler changed in a
        \\                   git range, aggregate a repo-level behavioral verdict,
        \\                   and emit a PR-ready report. Exit 1 on `breaking`.
        \\                   Flags: [--base REF] [--head REF] [--format md|json]
        \\                          [--out PATH].
        \\                   Defaults: --base origin/main (then main), head is the
        \\                   working tree, --format md.
        \\
        \\Refs may be HEAD, HEAD~N, or a contract sha prefix.
        \\Ledger file: .zttp/proofs.jsonl
        \\
    );
}

// ---------------------------------------------------------------------------
// list
// ---------------------------------------------------------------------------

fn listCommand(allocator: std.mem.Allocator, stdout: *std.Io.Writer) !void {
    const events = try proof_ledger.readEvents(allocator);
    defer proof_ledger.freeEvents(allocator, events);

    if (events.len == 0) {
        try stdout.writeAll("No proofs recorded yet. Run `zttp deploy`, `zttp dev --watch --prove`, or `zts check` to populate .zttp/proofs.jsonl.\n");
        return;
    }

    try stdout.writeAll(list_header);
    const max_rows: usize = 10;
    const start: usize = if (events.len > max_rows) events.len - max_rows else 0;
    try printRows(allocator, stdout, events, start, null);
}

const list_header = "Time              Kind    Sha       Verdict     Surface\n";

/// Print one row per event in `events[start_idx..]`, using each row's
/// preceding event as the baseline for delta classification.
fn printRows(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    events: []const proof_ledger.Event,
    start_idx: usize,
    previous: ?*const review.ReviewFacts,
) !void {
    for (events[start_idx..], start_idx..) |ev, idx| {
        try writeListRow(allocator, stdout, &ev, if (idx == 0) previous else &events[idx - 1].facts);
    }
}

fn writeListRow(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    ev: *const proof_ledger.Event,
    baseline: ?*const review.ReviewFacts,
) !void {
    var ts_buf: [20]u8 = undefined;
    const ts_str = formatTimestampShort(ev.ts_unix_ms, ts_buf[0..]);

    const sha = ev.facts.contract_sha;
    const sha_short = sha[0..@min(sha.len, 8)];

    var delta = try review.deriveDelta(allocator, &ev.facts, baseline);
    defer delta.deinit(allocator);

    try stdout.print("{s}  {s:<6}  {s:<8}  {s:<11} {d}r/{d}e/{d}h/{d}c/{d}cap\n", .{
        ts_str,
        ev.kind.toString(),
        sha_short,
        review.classify(&delta).slug(),
        ev.facts.routes.len,
        ev.facts.env_keys.len,
        ev.facts.egress_endpoints.len,
        ev.facts.cache_namespaces.len,
        ev.facts.capabilities.len,
    });
}

// ---------------------------------------------------------------------------
// show
// ---------------------------------------------------------------------------

fn showCommand(
    allocator: std.mem.Allocator,
    rest: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (rest.len == 0) {
        try stderr.writeAll("zttp proofs show requires a ref (HEAD, HEAD~N, or a contract sha prefix).\n");
        return error.MissingRefArgument;
    }
    if (rest.len > 1) {
        try stderr.writeAll("zttp proofs show accepts exactly one ref.\n");
        return error.TooManyArguments;
    }

    const events = try proof_ledger.readEvents(allocator);
    defer proof_ledger.freeEvents(allocator, events);

    const idx = try resolveRefOrExplain(events, rest[0], stderr);
    try renderHistorical(allocator, &events[idx], if (idx == 0) null else &events[idx - 1].facts, stdout);
}

fn diffCommand(
    allocator: std.mem.Allocator,
    rest: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (rest.len < 2) {
        try stderr.writeAll("zttp proofs diff requires two refs: <a> <b> (a = baseline, b = current).\n");
        return error.MissingRefArgument;
    }
    if (rest.len > 2) {
        try stderr.writeAll("zttp proofs diff accepts exactly two refs.\n");
        return error.TooManyArguments;
    }

    const events = try proof_ledger.readEvents(allocator);
    defer proof_ledger.freeEvents(allocator, events);

    const a_idx = try resolveRefOrExplain(events, rest[0], stderr);
    const b_idx = try resolveRefOrExplain(events, rest[1], stderr);

    try renderHistorical(allocator, &events[b_idx], &events[a_idx].facts, stdout);
}

/// Tail the ledger forever: print existing entries, then poll every 500 ms
/// and emit any newly appended rows. Exits only on signal (Ctrl+C) or an
/// unrecoverable read error.
fn watchCommand(allocator: std.mem.Allocator, stdout: *std.Io.Writer) !void {
    var io_backend = shared.threadedIo(allocator);
    defer io_backend.deinit();
    const io = io_backend.io();

    var follower = proof_ledger.Follower{};
    defer follower.deinit(allocator);
    var previous: ?proof_ledger.Event = null;
    defer if (previous) |*event| event.deinit(allocator);
    var printed_header = false;

    while (true) {
        {
            var result = try follower.poll(allocator);
            defer result.deinit(allocator);

            if (result.reset) {
                if (previous) |*event| event.deinit(allocator);
                previous = null;
            }

            if (result.events.items.len > 0) {
                if (!printed_header) {
                    try stdout.writeAll(list_header);
                    printed_header = true;
                }
                try printRows(allocator, stdout, result.events.items, 0, if (previous) |*event| &event.facts else null);
                try stdout.flush();

                if (previous) |*event| event.deinit(allocator);
                previous = result.events.pop();
            }
        }

        try std.Io.sleep(io, .fromMilliseconds(500), .awake);
    }
}

fn resolveRefOrExplain(
    events: []const proof_ledger.Event,
    text: []const u8,
    stderr: *std.Io.Writer,
) !usize {
    const ref = proof_ledger.parseRef(text) catch {
        try stderr.writeAll("Invalid ref. Expected HEAD, HEAD~N, or a contract sha prefix.\n");
        return error.InvalidRef;
    };
    return proof_ledger.resolve(events, ref) catch |err| {
        switch (err) {
            error.NoEvents => try stderr.writeAll("No proofs recorded yet.\n"),
            error.OutOfRange => try stderr.writeAll("Ref points before the start of the ledger.\n"),
            error.NotFound => try stderr.writeAll("No event matches that contract sha prefix.\n"),
            error.Ambiguous => try stderr.writeAll("Contract sha prefix is ambiguous; provide more characters.\n"),
        }
        return err;
    };
}

/// `card.current` borrows `ev.facts`; calling `DeployReview.deinit` would
/// double-free the event. The owned `delta` is freed below.
fn renderHistorical(
    allocator: std.mem.Allocator,
    ev: *const proof_ledger.Event,
    baseline: ?*const review.ReviewFacts,
    stdout: *std.Io.Writer,
) !void {
    var delta = try review.deriveDelta(allocator, &ev.facts, baseline);
    defer delta.deinit(allocator);

    var card = review.DeployReview{
        .handler_path = ev.handler_path,
        .service_name = ev.service_name orelse "(unrecorded)",
        .current = ev.facts,
        .baseline = baseline,
        .delta = delta,
    };
    try review.renderReviewCard(&card, stdout);
}

// ---------------------------------------------------------------------------
// Formatting helpers
// ---------------------------------------------------------------------------

/// Writes "YYYY-MM-DD HH:MM" UTC into `buf` (must be ≥16 bytes).
fn formatTimestampShort(ts_unix_ms: i64, buf: []u8) []const u8 {
    std.debug.assert(buf.len >= 16);
    const secs_i64 = @divFloor(ts_unix_ms, std.time.ms_per_s);
    const seconds_since_epoch: u64 = if (secs_i64 <= 0) 0 else @intCast(secs_i64);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds_since_epoch };
    const epoch_day = epoch_seconds.getEpochDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    const written = std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year_day.year,
        @backingInt(month_day.month),
        @as(u16, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
    }) catch return buf[0..0];
    return written;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const chdirTmpForTest = proof_ledger.chdirTmpForTest;
const buildFactsForTest = proof_ledger.buildFactsForTest;

test "list: empty ledger prints help-style hint" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{}, &out.writer, &err.writer);
    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "No proofs recorded yet") != null);
    try testing.expect(std.mem.find(u8, text, ".zttp/proofs.jsonl") != null);
}

test "list: tabulates two events with verdicts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-aaaaaa", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-bbbbbb", true);
    defer f2.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 1_700_000_000_000,
    });
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f2,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 1_700_000_060_000,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();
    try runWith(testing.allocator, &.{"list"}, &out.writer, &err.writer);

    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "Time") != null);
    try testing.expect(std.mem.find(u8, text, "Kind") != null);
    try testing.expect(std.mem.find(u8, text, "deploy") != null);
    try testing.expect(std.mem.find(u8, text, "sha-aaaa") != null);
    try testing.expect(std.mem.find(u8, text, "sha-bbbb") != null);
    // First row has no baseline -> safe; second adds a route -> safe_with_additions.
    try testing.expect(std.mem.find(u8, text, "safe") != null);
    try testing.expect(std.mem.find(u8, text, "safe_with_additions") != null);
    // Surface column for second row: 1 route, 0 env, 0 egress, 0 cache, 0 caps.
    try testing.expect(std.mem.find(u8, text, "1r/1e/0h/0c/0cap") != null);
}

test "show HEAD: re-renders the latest card" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-old11", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-new22", true);
    defer f2.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 1,
    });
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f2,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 2,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();
    try runWith(testing.allocator, &.{ "show", "HEAD" }, &out.writer, &err.writer);

    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "Proof review:") != null);
    try testing.expect(std.mem.find(u8, text, "Handler:    src/handler.ts") != null);
    try testing.expect(std.mem.find(u8, text, "Contract:   sha-new22") != null);
    try testing.expect(std.mem.find(u8, text, "Baseline:   sha-old11") != null);
    try testing.expect(std.mem.find(u8, text, "+ route /healthz") != null);
    try testing.expect(std.mem.find(u8, text, "Verdict:    safe_with_additions") != null);
}

test "show with sha prefix: resolves and renders" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-aaa", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-bbb", false);
    defer f2.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "h.ts",
        .now_unix_ms = 1,
    });
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f2,
        .handler_path = "h.ts",
        .now_unix_ms = 2,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();
    try runWith(testing.allocator, &.{ "show", "sha-bbb" }, &out.writer, &err.writer);

    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "Contract:   sha-bbb") != null);
}

test "show without ref returns MissingRefArgument" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try testing.expectError(
        error.MissingRefArgument,
        runWith(testing.allocator, &.{"show"}, &out.writer, &err.writer),
    );
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "requires a ref") != null);
}

test "gate refuses the removed --no-sign flag" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try testing.expectError(
        error.UnknownArgument,
        runWith(testing.allocator, &.{ "gate", "--no-sign" }, &out.writer, &err.writer),
    );
    try testing.expectEqualStrings("zttp proofs gate: unknown argument `--no-sign`\n", err.writer.buffered());
    try testing.expectEqualStrings("", out.writer.buffered());
}

test "help subcommand prints usage" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{"--help"}, &out.writer, &err.writer);
    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "Usage:") != null);
    try testing.expect(std.mem.find(u8, text, "list") != null);
    try testing.expect(std.mem.find(u8, text, "show <ref>") != null);
}

test "replay is no longer a proofs subcommand" {
    try testing.expectError(error.UnknownSubcommand, parseSubcommand(&.{"replay"}));

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{"--help"}, &out.writer, &err.writer);
    try testing.expect(std.mem.find(u8, out.writer.buffered(), "replay <capsule>") == null);
}

test "verify explains a manifest without a contract component" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try std.Io.Dir.cwd().createDirPath(std.testing.io, "bundle");
    try zts.file_io.writeFile(testing.allocator, "bundle/trace.jsonl", "valid-replay");
    try zts.file_io.writeFile(
        testing.allocator,
        "bundle/bundle.json",
        "{\"toolVersion\":\"" ++ bundle_mod.tool_version ++ "\",\"components\":{\"replay\":{\"path\":\"trace.jsonl\",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}",
    );

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    const result = runWith(testing.allocator, &.{ "verify", "bundle" }, &out.writer, &err.writer);
    try testing.expectError(error.InvalidManifest, result);
    try testing.expect(isExpectedUserError(error.InvalidManifest));
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "no toolVersion") == null);
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "missing required 'contract' component") != null);
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "expected a contract component") != null);
}

test "formatTimestampShort handles negative timestamps without panicking" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01 00:00", formatTimestampShort(-1, &buf));
    try testing.expectEqualStrings("1970-01-01 00:00", formatTimestampShort(std.math.minInt(i64), &buf));
    try testing.expectEqualStrings("1970-01-01 00:00", formatTimestampShort(0, &buf));
}

test "diff: renders b's card with a as baseline" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-baseline", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-current", true);
    defer f2.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 1,
    });
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f2,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 2,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{ "diff", "HEAD~1", "HEAD" }, &out.writer, &err.writer);
    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "Contract:   sha-current") != null);
    try testing.expect(std.mem.find(u8, text, "Baseline:   sha-baseline") != null);
    try testing.expect(std.mem.find(u8, text, "+ route /healthz") != null);
    try testing.expect(std.mem.find(u8, text, "Verdict:    safe_with_additions") != null);
}

test "diff: reverse order surfaces removals" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-old", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-new", true);
    defer f2.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 1,
    });
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f2,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 2,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    // Reverse order: a=newer, b=older. The route present in `a` is a removal in the diff.
    try runWith(testing.allocator, &.{ "diff", "HEAD", "HEAD~1" }, &out.writer, &err.writer);
    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "- route /healthz") != null);
    try testing.expect(std.mem.find(u8, text, "Verdict:    breaking") != null);
}

test "diff: missing or extra args fail with explanation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try testing.expectError(
        error.MissingRefArgument,
        runWith(testing.allocator, &.{ "diff", "HEAD" }, &out.writer, &err.writer),
    );
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "requires two refs") != null);

    err.writer.end = 0;
    try testing.expectError(
        error.TooManyArguments,
        runWith(testing.allocator, &.{ "diff", "HEAD", "HEAD~1", "HEAD~2" }, &out.writer, &err.writer),
    );
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "exactly two refs") != null);
}

test "diff: identity diff against same ref is empty + safe" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-only", true);
    defer f1.deinit(testing.allocator);
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 1,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{ "diff", "HEAD", "HEAD" }, &out.writer, &err.writer);
    const text = out.writer.buffered();
    // Same event on both sides: contract == baseline, no add/remove bullets, verdict safe.
    try testing.expect(std.mem.find(u8, text, "Contract:   sha-only") != null);
    try testing.expect(std.mem.find(u8, text, "Baseline:   sha-only") != null);
    try testing.expect(std.mem.find(u8, text, "Verdict:    safe") != null);
    try testing.expect(std.mem.find(u8, text, "+ route") == null);
    try testing.expect(std.mem.find(u8, text, "- route") == null);
}

test "show: too many refs returns TooManyArguments" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try testing.expectError(
        error.TooManyArguments,
        runWith(testing.allocator, &.{ "show", "HEAD", "HEAD~1" }, &out.writer, &err.writer),
    );
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "exactly one ref") != null);
}

test "diff: bad ref reports through stderr" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-only", false);
    defer f1.deinit(testing.allocator);
    try proof_ledger.appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "h.ts",
        .now_unix_ms = 1,
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try testing.expectError(
        error.NotFound,
        runWith(testing.allocator, &.{ "diff", "sha-only", "missing" }, &out.writer, &err.writer),
    );
    try testing.expect(std.mem.find(u8, err.writer.buffered(), "No event matches") != null);
}

test "printRows: prints only events from start_idx onward" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-aaa", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-bbb", true);
    defer f2.deinit(testing.allocator);
    var f3 = try buildFactsForTest(testing.allocator, "sha-ccc", true);
    defer f3.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .deploy, .facts = &f1, .handler_path = "h.ts", .now_unix_ms = 1 });
    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .swap, .facts = &f2, .handler_path = "h.ts", .now_unix_ms = 2 });
    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .perf, .facts = &f3, .handler_path = "h.ts", .now_unix_ms = 3 });

    const events = try proof_ledger.readEvents(testing.allocator);
    defer proof_ledger.freeEvents(testing.allocator, events);

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();

    // start_idx=2 should print only the third event.
    try printRows(testing.allocator, &out.writer, events, 2, null);
    const text = out.writer.buffered();
    try testing.expect(std.mem.find(u8, text, "sha-ccc") != null);
    try testing.expect(std.mem.find(u8, text, "sha-aaa") == null);
    try testing.expect(std.mem.find(u8, text, "sha-bbb") == null);
    // Verdict for ccc vs bbb baseline: identical facts -> safe.
    try testing.expect(std.mem.find(u8, text, "safe") != null);
    // Newline-terminated single row.
    var newline_count: usize = 0;
    for (text) |c| if (c == '\n') {
        newline_count += 1;
    };
    try testing.expectEqual(@as(usize, 1), newline_count);
}

test "printRows: start_idx=0 includes baseline=null for the first row" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-only", true);
    defer f1.deinit(testing.allocator);

    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .deploy, .facts = &f1, .handler_path = "h.ts", .now_unix_ms = 1 });

    const events = try proof_ledger.readEvents(testing.allocator);
    defer proof_ledger.freeEvents(testing.allocator, events);

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();

    try printRows(testing.allocator, &out.writer, events, 0, null);
    const text = out.writer.buffered();
    // First-row classification has no baseline -> verdict safe regardless of facts.
    try testing.expect(std.mem.find(u8, text, "safe") != null);
    try testing.expect(std.mem.find(u8, text, "sha-only") != null);
}

test "watch compares the first append with the previous event" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var before = try buildFactsForTest(testing.allocator, "sha-before", false);
    defer before.deinit(testing.allocator);
    var after = try buildFactsForTest(testing.allocator, "sha-after", true);
    defer after.deinit(testing.allocator);
    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .deploy, .facts = &before, .handler_path = "h.ts", .now_unix_ms = 1 });
    try proof_ledger.appendEvent(testing.allocator, .{ .kind = .swap, .facts = &after, .handler_path = "h.ts", .now_unix_ms = 2 });

    const events = try proof_ledger.readEvents(testing.allocator);
    defer proof_ledger.freeEvents(testing.allocator, events);
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();

    try printRows(testing.allocator, &out.writer, events[1..], 0, &events[0].facts);
    try testing.expect(std.mem.find(u8, out.writer.buffered(), "safe_with_additions") != null);
}

test "formatTimestampShort: known epoch" {
    var buf: [20]u8 = undefined;
    // 2024-01-01T00:00:00Z = 1_704_067_200 s = 1_704_067_200_000 ms
    const out = formatTimestampShort(1_704_067_200_000, buf[0..]);
    try testing.expectEqualStrings("2024-01-01 00:00", out);
}

test "bundle --help prints its usage and succeeds" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    defer err.deinit();

    try runWith(testing.allocator, &.{ "bundle", "--help" }, &out.writer, &err.writer);
    try testing.expect(std.mem.startsWith(u8, out.writer.buffered(), "Usage: zttp proofs bundle "));
    try testing.expectEqualStrings("", err.writer.buffered());
}
