//! End-to-end proof for the deterministic stand-in seeds. A scripted model
//! client returns the turns a model would return, and the real loop, registry,
//! tools, and veto judge them.

const std = @import("std");
const app = @import("../app.zig");
const expert_workflow = @import("../expert_workflow.zig");
const codegen_types = @import("../expert_codegen_types.zig");
const loop = @import("../loop.zig");
const propose_change_set = @import("../providers/propose_change_set.zig");
const transcript_mod = @import("../transcript.zig");
const turn = @import("../turn.zig");
const IsolatedTmp = @import("../test_support/tmp.zig").IsolatedTmp;
const cwd_support = @import("../test_support/cwd.zig");
const defect_seeds = @import("standin/defect_seeds.zig");
const hole_seeds = @import("standin/hole_seeds.zig");
const prove_probe = @import("../test_support/prove_probe.zig");
const range_tests = @import("standin_range_tests.zig");
const zts = @import("zts");

comptime {
    _ = range_tests;
}

const testing = std.testing;

const Arm = union(enum) {
    seeded: *const defect_seeds.DefectSeed,
    hole: *const hole_seeds.HoleSeed,
};

/// A `loop.ModelClient` that answers each request with the next scripted turn.
///
/// The seeded arm reads the facts first, submits the seed's bad draft, and
/// submits the good draft only when the transcript holds a veto rejection. The
/// hole arm reads the file, publishes its holes, fills the first hole of the
/// last tool result, and applies the proposed content of the fill result. A
/// test resets `step` before each turn, because a turn starts its script over.
const ScriptedClient = struct {
    arm: Arm,
    /// The handler file, read from disk by the hole arm to pick the next expression.
    handler_path: []const u8 = "",
    file: []const u8 = "handler.ts",
    /// Requests answered in the current turn.
    step: usize = 0,
    /// Requests answered in all turns. Numbers the tool call ids.
    calls: usize = 0,
    /// Set on the retry call of the seeded arm: whether the rejection that the
    /// client received holds the seed's diagnostic code. Null when no retry call
    /// reached the client.
    retry_rejection_holds_code: ?bool = null,

    fn requestFn(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        transcript: *const transcript_mod.Transcript,
        extra_user_text: ?[]const u8,
    ) anyerror!loop.ModelCallResult {
        const self: *ScriptedClient = @ptrCast(@alignCast(ctx));
        _ = extra_user_text;
        const step = self.step;
        self.step += 1;
        self.calls += 1;
        return switch (self.arm) {
            .seeded => |seed| try self.seededTurn(arena, transcript, seed, step),
            .hole => |seed| try self.holeTurn(arena, transcript, seed, step),
        };
    }

    fn asClient(self: *ScriptedClient) loop.ModelClient {
        return .{ .context = self, .request_fn = requestFn };
    }

    fn seededTurn(
        self: *ScriptedClient,
        arena: std.mem.Allocator,
        transcript: *const transcript_mod.Transcript,
        seed: *const defect_seeds.DefectSeed,
        step: usize,
    ) !loop.ModelCallResult {
        return switch (step) {
            0 => try self.toolCall(arena, "zts_expert_verify_paths", .{ .file = self.file }),
            1 => try self.toolCall(arena, "pi_repair_plan", .{ .path = self.file }),
            2 => try self.toolCall(arena, "workspace_read_file", .{ .path = self.file }),
            3 => try self.applyCall(arena, seed.bad_draft),
            4 => blk: {
                const rejection = lastRejection(transcript) orelse
                    break :blk finalText(
                        "The seeded draft was not rejected, so there is nothing to repair.",
                    );
                // `prove` names only the first of several new codes; the range gate pins that one.
                const named_code = range_tests.pinnedFirstProofCode(seed.id) orelse seed.code;
                self.retry_rejection_holds_code = std.mem.find(u8, rejection, named_code) != null;
                break :blk try self.applyCall(arena, seed.good_draft);
            },
            else => finalText(
                "The seeded violation-fix arm is complete. No further step is available.",
            ),
        };
    }

    fn holeTurn(
        self: *ScriptedClient,
        arena: std.mem.Allocator,
        transcript: *const transcript_mod.Transcript,
        seed: *const hole_seeds.HoleSeed,
        step: usize,
    ) !loop.ModelCallResult {
        return switch (step) {
            0 => try self.toolCall(arena, "workspace_read_file", .{ .path = self.file }),
            1 => try self.toolCall(arena, "zts_expert_query", .{ .operation = "holes", .path = self.file }),
            2 => blk: {
                const output = lastToolResult(transcript) orelse return error.MissingHoleFrame;
                const frame = try std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{});
                if (frame != .object) return error.InvalidHoleFrame;
                const holes = frame.object.get("holes") orelse return error.InvalidHoleFrame;
                if (holes != .array or holes.array.items.len == 0) return error.InvalidHoleFrame;
                const first = holes.array.items[0];
                if (first != .object) return error.InvalidHoleFrame;
                const line = first.object.get("line") orelse return error.InvalidHoleFrame;
                const column = first.object.get("column") orelse return error.InvalidHoleFrame;
                if (line != .integer or column != .integer) return error.InvalidHoleFrame;
                const source = try zts.file_io.readFile(arena, self.handler_path, 1024 * 1024);
                const expression = try hole_seeds.nextExpressionForSource(arena, seed, source) orelse
                    return error.NoNextHoleExpression;
                break :blk try self.toolCall(arena, "zts_expert_fill_hole", .{
                    .path = self.file,
                    .line = line.integer,
                    .column = column.integer,
                    .expression = expression,
                });
            },
            3 => blk: {
                const output = lastToolResult(transcript) orelse return error.MissingFillResult;
                const fill = try std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{});
                if (fill != .object) return error.InvalidFillResult;
                const ok = fill.object.get("ok") orelse return error.InvalidFillResult;
                if (ok != .bool or !ok.bool) return error.InvalidFillResult;
                const content = fill.object.get("proposed_content") orelse return error.InvalidFillResult;
                if (content != .string) return error.InvalidFillResult;
                break :blk try self.applyCall(arena, content.string);
            },
            else => finalText(
                "The scripted fill-hole arm is complete. No further step is available.",
            ),
        };
    }

    fn applyCall(self: *ScriptedClient, arena: std.mem.Allocator, content: []const u8) !loop.ModelCallResult {
        return self.toolCall(arena, "propose_change_set", .{
            .changes = .{.{ .file = self.file, .content = content }},
        });
    }

    /// One tool call, passed through the same change-set remap the local client applies.
    fn toolCall(
        self: *ScriptedClient,
        arena: std.mem.Allocator,
        name: []const u8,
        args: anytype,
    ) !loop.ModelCallResult {
        const calls = try arena.alloc(turn.ToolCall, 1);
        calls[0] = .{
            .id = try std.fmt.allocPrint(arena, "standin-call-{d}", .{self.calls}),
            .name = name,
            .args_json = try std.json.Stringify.valueAlloc(arena, args, .{}),
        };
        const reply = try propose_change_set.maybeRemap(arena, .{ .response = .{ .tool_calls = calls } }, "tool_calls");
        return .{ .reply = reply, .stop_reason = "tool_calls" };
    }
};

fn finalText(text: []const u8) loop.ModelCallResult {
    return .{ .reply = .{ .response = .{ .final_text = text } }, .stop_reason = "stop" };
}

fn lastToolResult(transcript: *const transcript_mod.Transcript) ?[]const u8 {
    var last: ?[]const u8 = null;
    for (transcript.entries.items) |entry| {
        switch (entry) {
            .tool_result => |result| last = result.llm_text,
            else => {},
        }
    }
    return last;
}

fn lastRejection(transcript: *const transcript_mod.Transcript) ?[]const u8 {
    var last: ?[]const u8 = null;
    for (transcript.entries.items) |entry| {
        switch (entry) {
            .tool_result => |result| {
                if (std.mem.startsWith(u8, result.llm_text, loop.veto_reject_preamble)) last = result.llm_text;
            },
            else => {},
        }
    }
    return last;
}

/// Whether any text the transcript carries names `needle`.
fn transcriptNames(transcript: *const transcript_mod.Transcript, needle: []const u8) bool {
    for (transcript.entries.items) |entry| {
        const text: ?[]const u8 = switch (entry) {
            .model_text => |value| value,
            .system_note => |value| value,
            .tool_result => |value| value.llm_text,
            .diagnostic_box => |value| value.llm_text,
            else => null,
        };
        if (text) |value| {
            if (std.mem.find(u8, value, needle) != null) return true;
        }
    }
    return false;
}

const SeedRun = struct {
    result: loop.TurnResult,
    on_disk: []u8,
    /// See `ScriptedClient.retry_rejection_holds_code`.
    retry_rejection_holds_code: ?bool,
    /// Whether the final transcript names the seed's diagnostic code.
    transcript_names_code: bool,
};

/// Drive one defect seed through the scripted client, the real loop, and the
/// real veto in its own workspace, and hand back the turn result plus the bytes
/// on disk afterwards.
fn runSeedArm(
    allocator: std.mem.Allocator,
    seed: *const defect_seeds.DefectSeed,
) !SeedRun {
    var tmp = try IsolatedTmp.init(allocator, "standin-seed");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, "handler.ts", seed.seed_source);

    // A seed that carries project context gets a real project to carry it.
    // Writing the manifest and letting the veto discover the policy exercises
    // the path a user actually has - `zttp.json` -> `policy` -> the check -
    // rather than handing the policy straight to the analyzer, which would
    // prove the rule fires and nothing about whether a project can reach it.
    if (seed.policy_json) |policy_json| {
        try tmp.writeFile(allocator, "policy.json", policy_json);
        if (seed.sql_schema) |schema| {
            try tmp.writeFile(allocator, "schema.sql", schema);
            try tmp.writeFile(
                allocator,
                "zttp.json",
                "{ \"entry\": \"handler.ts\", \"policy\": \"policy.json\", \"sqlite\": \"schema.sql\" }\n",
            );
        } else {
            try tmp.writeFile(
                allocator,
                "zttp.json",
                "{ \"entry\": \"handler.ts\", \"policy\": \"policy.json\" }\n",
            );
        }
    }

    var registry = try app.buildRegistry(allocator);
    defer registry.deinit(allocator);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(allocator);
    var client: ScriptedClient = .{ .arm = .{ .seeded = seed } };

    const saved_cwd = try cwd_support.cwdPathAlloc(allocator);
    defer restoreCwd(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);

    const result = try loop.runTurnWith(
        allocator,
        client.asClient(),
        &registry,
        &transcript,
        seed.ask,
        .{
            .workspace_root = tmp.abs_path,
            // The retry arm needs at least two, and this is the only place in
            // the stand-in suite that spends a second attempt.
            .max_attempts = 3,
            .approval_fn = loop.ApprovalFn.fromFn(loop.autoApprove),
            .replay_mode = false,
            .turn_timeout_ms = 0,
        },
    );

    const handler_path = try tmp.childPath(allocator, "handler.ts");
    const on_disk = try zts.file_io.readFile(allocator, handler_path, 1024 * 1024);
    return .{
        .result = result,
        .on_disk = on_disk,
        .retry_rejection_holds_code = client.retry_rejection_holds_code,
        .transcript_names_code = transcriptNames(&transcript, seed.code),
    };
}

// The rejection half of the loop, offline for the first time. Every stand-in
// draft before this was authored to pass the same veto that judges it, so a
// failed tool result, the retry nudge, and the second draft that follows were
// reachable only by spending live model turns.
//
// The negative observables carry these gates. `applied_change_set` alone is satisfied
// by a first draft that simply passed, which is precisely the arm not running.
test "stand-in seeded arm: a rejected draft is repaired on the retry round trip" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var checked: usize = 0;
    for (&defect_seeds.seeds) |*seed| {
        if (seed.class != .model_retry) continue;
        checked += 1;

        const run = try runSeedArm(allocator, seed);
        try testing.expect(!run.result.rawFirstDraftVetoPass());
        try testing.expect(!run.result.firstAttemptGreen());
        try testing.expectEqual(@as(u32, 1), run.result.veto_retry_count);
        try testing.expect(run.result.applied_change_set);
        try testing.expectEqualStrings(seed.good_draft, run.on_disk);
        // The request that the client receives on the retry call names the
        // seed's own diagnostic. A client that retried on any rejection would
        // repair a draft that failed for another reason.
        try testing.expectEqual(@as(?bool, true), run.retry_rejection_holds_code);
    }

    // Floor: a class emptied upstream would leave this loop iterating nothing
    // and reporting a clean run over no rejection at all.
    try testing.expect(checked >= 2);
    std.debug.print("[standin-gate] seeded retry arm {d}/{d} seeds\n", .{ checked, checked });
}

test "stand-in seeded arm: compiler repair lands without a model retry" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var checked: usize = 0;
    for (&defect_seeds.seeds) |*seed| {
        if (seed.class != .compiler_repair) continue;
        checked += 1;

        const run = try runSeedArm(allocator, seed);
        try testing.expect(!run.result.rawFirstDraftVetoPass());
        try testing.expectEqual(codegen_types.DraftQuality.compiler_repaired, run.result.draft_quality);
        try testing.expect(run.result.firstAttemptGreen());
        try testing.expect(run.result.compiler_authored_apply);
        try testing.expectEqual(@as(u32, 0), run.result.veto_retry_count);
        // Four model turns gather facts and submit the bad draft. The
        // compiler repair lands immediately after that rejection, with no fifth
        // turn asking a model to redraft it.
        try testing.expectEqual(@as(u8, 4), run.result.roundtrips);
        try testing.expect(run.result.applied_change_set);
        try testing.expectEqualStrings(seed.good_draft, run.on_disk);
        try testing.expectEqual(@as(?bool, null), run.retry_rejection_holds_code);
        // No retry call reaches the client, so the rejection lives in the transcript only.
        try testing.expect(run.transcript_names_code);
    }

    try testing.expect(checked >= 2);
    std.debug.print("[standin-gate] compiler repair arm {d}/{d} seeds\n", .{ checked, checked });
}

// Salvage is the other half, and it is a different claim: the model-authored
// bytes are rejected by the checker and rescued by normalization, so the model
// never sees a rejection. It counts as first-attempt green, never as a raw
// first-draft pass. Asserting `veto_retry_count == 0` separates this arm from a
// retry that happened to land the same canonical bytes.
test "stand-in seeded arm: a canonical slip is salvaged without a retry" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var checked: usize = 0;
    for (&defect_seeds.seeds) |*seed| {
        if (seed.class != .salvaged) continue;
        checked += 1;

        const run = try runSeedArm(allocator, seed);
        try testing.expect(!run.result.rawFirstDraftVetoPass());
        try testing.expect(run.result.firstAttemptGreen());
        try testing.expectEqual(codegen_types.DraftQuality.normalized, run.result.draft_quality);
        try testing.expectEqual(@as(u32, 0), run.result.veto_retry_count);
        try testing.expect(run.result.applied_change_set);
        try testing.expectEqual(@as(?bool, null), run.retry_rejection_holds_code);

        // The exact claim, not "different from these bytes". A gate asserting
        // only difference passes when the arm submits a clean draft and no
        // salvage happens at all - which is the opposite of what it reports, and
        // is what the probe found. The bytes on disk must be precisely what
        // normalizing the bad draft produces.
        var normalized = try prove_probe.observe(allocator, .{
            .baseline = seed.seed_source,
            .candidate = seed.bad_draft,
            .policy_json = seed.policy_json,
            .sql_schema = seed.sql_schema,
        });
        defer normalized.deinit(allocator);
        if (!normalized.accepted or !normalized.salvaged(seed.bad_draft)) {
            std.debug.print("[standin-gate] seed {s}: nothing was normalized\n", .{seed.id});
            return error.SeedNotSalvaged;
        }
        try testing.expectEqualStrings(normalized.candidate, run.on_disk);
        try testing.expect(!std.mem.eql(u8, run.on_disk, seed.bad_draft));
    }

    try testing.expect(checked >= 2);
    std.debug.print("[standin-gate] seeded salvage arm {d}/{d} seeds\n", .{ checked, checked });
}

// The seed table has to describe the sources it carries, or a seed edited from
// two holes to one keeps its name and quietly stops testing what the name says.
test "stand-in hole seeds declare the holes their sources carry" {
    try testing.expect(hole_seeds.seeds.len >= 2);
    var with_two: usize = 0;
    for (hole_seeds.seeds) |seed| {
        try testing.expectEqual(seed.holes, hole_seeds.countHoles(seed.source));
        try testing.expectEqual(seed.holes, seed.expressions.len);
        const first_expression = try hole_seeds.nextExpressionForSource(testing.allocator, &seed, seed.source);
        try testing.expectEqualStrings(seed.expressions[0], first_expression.?);
        const selected = try hole_seeds.findBySource(testing.allocator, seed.source) orelse
            return error.HoleSeedSourceSelectsNothing;
        try testing.expectEqualStrings(seed.id, selected.id);
        try testing.expectEqual(
            expert_workflow.TaskKind.hole_fill,
            expert_workflow.classify(seed.ask).kind,
        );
        if (seed.holes >= 2) with_two += 1;
    }
    // The multi-turn composition gate below needs a multi-hole seed to exist.
    try testing.expect(with_two >= 1);

    const single = hole_seeds.findById("single-hole") orelse return error.MissingHoleSeed;
    const foreign =
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  const other = 9;
        \\  return hole();
        \\}
    ;
    try testing.expect(try hole_seeds.nextExpressionForSource(testing.allocator, single, foreign) == null);
    try testing.expect(try hole_seeds.findBySource(testing.allocator, foreign) == null);
}

test "stand-in hole arm: two one-fill turns compose through publisher and apply" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const seed = hole_seeds.findById("two-holes") orelse return error.MissingHoleSeed;
    const asks = [_][]const u8{
        "Fill the hole on line 3 of handler.ts",
        "Replace the hole() in handler.ts with an expression",
    };
    var tmp = try IsolatedTmp.init(allocator, "standin-hole-compose");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, "handler.ts", seed.source);

    var registry = try app.buildRegistry(allocator);
    defer registry.deinit(allocator);
    var transcript: transcript_mod.Transcript = .{};
    defer transcript.deinit(allocator);
    const handler_path = try tmp.childPath(allocator, "handler.ts");
    var client: ScriptedClient = .{ .arm = .{ .hole = seed }, .handler_path = handler_path };

    const saved_cwd = try cwd_support.cwdPathAlloc(allocator);
    defer restoreCwd(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);

    const options: loop.RunOptions = .{
        .workspace_root = tmp.abs_path,
        .max_attempts = 1,
        .approval_fn = loop.ApprovalFn.fromFn(loop.autoApprove),
        .replay_mode = false,
        .turn_timeout_ms = 0,
    };
    client.step = 0;
    const first = try loop.runTurnWith(
        allocator,
        client.asClient(),
        &registry,
        &transcript,
        asks[0],
        options,
    );
    try testing.expect(first.applied_change_set);
    try testing.expectEqual(@as(u8, 4), first.roundtrips);

    const after_first = try zts.file_io.readFile(allocator, handler_path, 1024 * 1024);
    try testing.expectEqual(@as(usize, 1), hole_seeds.countHoles(after_first));
    try testing.expect(std.mem.find(u8, after_first, seed.expressions[0]) != null);

    client.step = 0;
    const second = try loop.runTurnWith(
        allocator,
        client.asClient(),
        &registry,
        &transcript,
        asks[1],
        options,
    );
    try testing.expect(second.applied_change_set);
    try testing.expectEqual(@as(u8, 4), second.roundtrips);

    const after_second = try zts.file_io.readFile(allocator, handler_path, 1024 * 1024);
    try testing.expectEqual(@as(usize, 0), hole_seeds.countHoles(after_second));
    for (seed.expressions) |expression| {
        try testing.expect(std.mem.find(u8, after_second, expression) != null);
    }
    try testing.expectEqual(@as(usize, 2), transcriptToolResultCount(&transcript, "zts_expert_query"));

    // The second publisher result must describe the file after the first fill,
    // not replay the original two-hole frame. Its remaining hole is the return
    // expression on line 4, and the first fill makes `label` available as an
    // unannotated binding there.
    const second_frame = transcriptToolResultAt(&transcript, "zts_expert_query", 1) orelse
        return error.MissingSecondHoleFrame;
    var parsed_frame = try std.json.parseFromSlice(std.json.Value, allocator, second_frame, .{});
    defer parsed_frame.deinit();
    if (parsed_frame.value != .object) return error.InvalidSecondHoleFrame;
    const holes = parsed_frame.value.object.get("holes") orelse return error.MissingSecondHoleFrameHoles;
    if (holes != .array) return error.InvalidSecondHoleFrameHoles;
    try testing.expectEqual(@as(usize, 1), holes.array.items.len);
    const hole = holes.array.items[0];
    if (hole != .object) return error.InvalidSecondHoleFrameHole;
    const line = hole.object.get("line") orelse return error.MissingSecondHoleFrameLine;
    const column = hole.object.get("column") orelse return error.MissingSecondHoleFrameColumn;
    if (line != .integer or column != .integer) return error.InvalidSecondHoleFrameCoordinates;
    try testing.expectEqual(@as(i64, 4), line.integer);
    try testing.expectEqual(@as(i64, 10), column.integer);
    try testing.expectEqualStrings("unknown", holeFrameBindingType(hole.object, "label") orelse
        return error.MissingPostFillLabelBinding);
    std.debug.print("[standin-gate] two hole fills compose across two offline turns\n", .{});
}

fn transcriptToolResultCount(
    transcript: *const transcript_mod.Transcript,
    tool_name: []const u8,
) usize {
    var count: usize = 0;
    for (transcript.entries.items) |entry| {
        switch (entry) {
            .tool_result => |result| {
                if (std.mem.eql(u8, result.tool_name, tool_name)) count += 1;
            },
            else => {},
        }
    }
    return count;
}

fn transcriptToolResultAt(
    transcript: *const transcript_mod.Transcript,
    tool_name: []const u8,
    ordinal: usize,
) ?[]const u8 {
    var found: usize = 0;
    for (transcript.entries.items) |entry| {
        switch (entry) {
            .tool_result => |result| {
                if (!std.mem.eql(u8, result.tool_name, tool_name)) continue;
                if (found == ordinal) return result.llm_text;
                found += 1;
            },
            else => {},
        }
    }
    return null;
}

fn holeFrameBindingType(
    hole: std.json.ObjectMap,
    name: []const u8,
) ?[]const u8 {
    const in_scope = hole.get("inScope") orelse return null;
    if (in_scope != .array) return null;
    for (in_scope.array.items) |binding| {
        if (binding != .object) continue;
        const binding_name = binding.object.get("name") orelse continue;
        const binding_type = binding.object.get("type") orelse continue;
        if (binding_name != .string or binding_type != .string) continue;
        if (std.mem.eql(u8, binding_name.string, name)) return binding_type.string;
    }
    return null;
}

fn restoreCwd(path: []const u8) void {
    std.Io.Threaded.chdir(path) catch |err| {
        std.debug.panic("failed to restore test cwd: {s}", .{@errorName(err)});
    };
}
