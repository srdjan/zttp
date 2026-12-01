//! Data gates for the deterministic stand-in range.

const std = @import("std");
const expert_workflow = @import("expert_workflow.zig");

const testing = std.testing;

// The stand-in test roots are compiled with the test filter pinned to
// "stand-in" (build.zig), so a test whose name omits that token is silently
// skipped while every gate still reports success. Nothing enforced the naming
// rule the filter depends on, so this reads both roots and does.
test "stand-in gate: every test in the stand-in roots is reachable through the pinned filter" {
    // Every module compiled into the root, not only the two roots themselves.
    // The filter is applied to the whole test binary, so a test in
    // `standin/defect_seeds.zig` named without the needle is skipped just as
    // silently.
    //
    // The residual gap is a new file: a module added under `standin/` and not
    // listed escapes this, and comptime cannot read a directory to close it.
    // The floor below is what makes the omission visible as the count stops
    // tracking the suite.
    const sources = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "standin_tests.zig", .text = @embedFile("standin_tests.zig") },
        .{ .name = "standin_range_tests.zig", .text = @embedFile("standin_range_tests.zig") },
        .{ .name = "standin/defect_seeds.zig", .text = @embedFile("standin/defect_seeds.zig") },
        .{ .name = "standin/hole_seeds.zig", .text = @embedFile("standin/hole_seeds.zig") },
    };

    var checked: usize = 0;
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.text, '\n');
        while (lines.next()) |line| {
            // Only declarations at column zero; a needle inside a string
            // literal (such as the one on this line) is not a declaration.
            if (!std.mem.startsWith(u8, line, "test \"")) continue;
            checked += 1;
            if (std.mem.find(u8, line, "stand-in") == null) {
                std.debug.print(
                    "[standin-gate] {s}: test name omits \"stand-in\" and would never run: {s}\n",
                    .{ source.name, line },
                );
                return error.TestNameEscapesPinnedFilter;
            }
        }
    }

    // Guards the guard: an @embedFile that silently resolved to nothing would
    // otherwise make this pass while checking no declarations at all.
    try testing.expect(checked >= 9);
    std.debug.print(
        "[standin-gate] filter reachability {d}/{d} test names over {d} sources\n",
        .{ checked, checked, sources.len },
    );
}

const unseeded_rules = @import("unseeded_rules");
const defect_seeds = @import("standin/defect_seeds.zig");
const hole_seeds = @import("standin/hole_seeds.zig");
const pi_goal_candidate = @import("tools/pi_goal_candidate.zig");
const prove_probe = @import("test_support/prove_probe.zig");
const zts = @import("zts");
const edit_simulate = @import("zts_cli").edit_simulate;

const GuardEvidenceCase = struct {
    seed_id: []const u8,
    family: zts.guard_catalog.Family,
    guarded_source: []const u8,
    literal_source: []const u8,
};

const guard_evidence_cases = [_]GuardEvidenceCase{
    .{
        .seed_id = "dynamic-capability",
        .family = .env,
        .guarded_source =
        \\import { env } from "zttp:env";
        \\function key(): string { return "APP_NAME"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { env(key()); return Response.json({ ok: true }); }
        \\
        ,
        .literal_source =
        \\import { env } from "zttp:env";
        \\function key(): string { return "APP_NAME"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { env("APP_NAME"); return Response.json({ ok: true }); }
        \\
        ,
    },
    .{
        .seed_id = "dynamic-capability-egress",
        .family = .egress,
        .guarded_source =
        \\import { fetch } from "zttp:fetch";
        \\function endpoint(): string { return "https://allowed.example.com"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { fetch(endpoint()); return Response.json({ ok: true }); }
        \\
        ,
        .literal_source =
        \\import { fetch } from "zttp:fetch";
        \\function endpoint(): string { return "https://allowed.example.com"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { fetch("https://allowed.example.com"); return Response.json({ ok: true }); }
        \\
        ,
    },
    .{
        .seed_id = "dynamic-capability-cache",
        .family = .cache,
        .guarded_source =
        \\import { cacheGet } from "zttp:cache";
        \\function namespace(): string { return "allowed_ns"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { cacheGet(namespace(), "key"); return Response.json({ ok: true }); }
        \\
        ,
        .literal_source =
        \\import { cacheGet } from "zttp:cache";
        \\function namespace(): string { return "allowed_ns"; }
        \\function handler(req: Request): Proof<Response, "cost_bounded"> { cacheGet("allowed_ns", "key"); return Response.json({ ok: true }); }
        \\
        ,
    },
};

fn guardEvidenceCase(seed_id: []const u8) ?GuardEvidenceCase {
    for (guard_evidence_cases) |case| {
        if (std.mem.eql(u8, seed_id, case.seed_id)) return case;
    }
    return null;
}

test "stand-in gate: defect seeds are well formed and select by their own code" {
    // Floors first. Both loops below are per-seed and per-class, so an emptied
    // table reports agreement over nothing.
    try testing.expect(defect_seeds.seeds.len >= 4);
    inline for (comptime std.enums.values(defect_seeds.VetoClass)) |class| {
        const n = defect_seeds.countOfClass(class);
        if (n < 2) {
            std.debug.print(
                "[standin-gate] veto class {s} has {d} seeds; a class with fewer than two" ++
                    " cannot show the behavior is the class rather than the seed\n",
                .{ @tagName(class), n },
            );
            return error.VetoClassUnderseeded;
        }
    }

    var in_registry: usize = 0;
    for (defect_seeds.seeds) |seed| {
        // Each ask must classify as a violation fix, or the arm never starts.
        try testing.expectEqual(
            expert_workflow.TaskKind.violation_fix,
            expert_workflow.classify(seed.ask).kind,
        );

        // And must select its own seed, not a neighbour's.
        const selected = defect_seeds.findByAsk(seed.ask) orelse return error.SeedAskSelectsNothing;
        try testing.expectEqualStrings(seed.id, selected.id);

        // Ids, not codes. A code no longer picks out one seed: ZTS602 has three,
        // one per guarded capability family, and each names its own family's
        // rejection. What has to stay unique is the id, because that is what
        // selection matches on, and the assertion above already proves every
        // ask reaches its own seed.
        var duplicate_ids: usize = 0;
        for (defect_seeds.seeds) |other| {
            if (std.mem.eql(u8, other.id, seed.id)) duplicate_ids += 1;
        }
        try testing.expectEqual(@as(usize, 1), duplicate_ids);

        if (zts.PolicyCatalog.findByCode(seed.code) != null) in_registry += 1;
    }

    // Not a requirement, a report. The parser, stripper, and type-checker
    // families carry no registry row and are where the non-salvageable
    // rejections live, so demanding registry membership would exclude exactly
    // the seeds the retry arm needs. One inside is enough to say the seeds are
    // not wholly outside what the policy hash covers.
    try testing.expect(in_registry >= 1);
    std.debug.print(
        "[standin-gate] defect seeds {d}; {d} carry a registry code, {d} do not\n",
        .{ defect_seeds.seeds.len, in_registry, defect_seeds.seeds.len - in_registry },
    );
}

test "stand-in gate: every enabled guard family has rejection and property-preserving guarded evidence" {
    // R19's rule, checked rather than asserted in a comment: a guard family may
    // be enabled only where a checked-in operation rejects without policy and
    // becomes guarded with policy without changing any proven Property. Which
    // family a seed covers is read from the policy section in the compiler's
    // diagnostic, not from anything the seed declares about itself.
    var covered = zts.guard_catalog.FamilySet{};
    var admitted = zts.guard_catalog.FamilySet{};
    var capability_seeds: usize = 0;
    const guard_policy =
        \\{ "env": { "allow": ["APP_NAME"] }, "egress": { "allow_endpoints": ["https://allowed.example.com"], "allow_address_scopes": ["public"] }, "cache": { "allow_namespaces": ["allowed_ns"] } }
        \\
    ;

    for (defect_seeds.seeds) |seed| {
        if (!std.mem.eql(u8, seed.code, "ZTS602")) continue;
        capability_seeds += 1;

        var raw = try edit_simulate.simulate(testing.allocator, .{
            .file = "handler.ts",
            .content = seed.bad_draft,
            .before = seed.seed_source,
            .policy_source = seed.policy_json,
            .sql_schema_path = null,
        });
        defer raw.deinit(testing.allocator);

        var seed_family: ?zts.guard_catalog.Family = null;
        for (raw.violations.items) |violation| {
            if (!violation.introduced_by_patch) continue;
            if (!std.mem.eql(u8, violation.code, "ZTS602")) continue;
            const help = violation.help orelse continue;
            if (std.mem.find(u8, help, "env.allow") != null) seed_family = .env;
            if (std.mem.find(u8, help, "egress.allow_endpoints") != null) seed_family = .egress;
            if (std.mem.find(u8, help, "cache.allow_namespaces") != null) seed_family = .cache;
            if (std.mem.find(u8, help, "sql.allow_queries") != null) seed_family = .sql;
        }
        const family = seed_family orelse return error.CapabilitySeedHasNoFamily;
        covered = covered.with(family);
        const evidence = guardEvidenceCase(seed.id) orelse return error.CapabilitySeedHasNoPositiveFixture;
        if (evidence.family != family) return error.CapabilitySeedFamilyMismatch;

        var uncovered = try edit_simulate.simulate(testing.allocator, .{
            .file = "handler.ts",
            .content = evidence.guarded_source,
            .before = null,
            .policy_source = "{}",
            .sql_schema_path = null,
        });
        defer uncovered.deinit(testing.allocator);
        var refused_without_policy = false;
        for (uncovered.violations.items) |violation| {
            if (std.mem.eql(u8, violation.severity, "error") and
                std.mem.eql(u8, violation.code, "ZTS602"))
            {
                refused_without_policy = true;
            }
        }
        if (!refused_without_policy) return error.GuardFixtureDidNotRequirePolicy;

        var guarded = try edit_simulate.simulate(testing.allocator, .{
            .file = "handler.ts",
            .content = evidence.guarded_source,
            .before = null,
            .policy_source = guard_policy,
            .sql_schema_path = null,
        });
        defer guarded.deinit(testing.allocator);

        for (guarded.violations.items) |violation| {
            if (!std.mem.eql(u8, violation.severity, "error")) continue;
            std.debug.print(
                "[standin-gate] covered family {s} still reports {s}: {s}\n",
                .{ @tagName(family), violation.code, violation.message },
            );
            if (std.mem.eql(u8, violation.code, "ZTS602")) return error.CoveredGuardStillRejected;
            return error.CoveredGuardHasOtherError;
        }
        var literal = try edit_simulate.simulate(testing.allocator, .{
            .file = "handler.ts",
            .content = evidence.literal_source,
            .before = null,
            .policy_source = guard_policy,
            .sql_schema_path = null,
        });
        defer literal.deinit(testing.allocator);
        for (literal.violations.items) |violation| {
            if (std.mem.eql(u8, violation.severity, "error")) return error.LiteralGuardFixtureHasError;
        }
        const literal_properties = literal.properties orelse return error.LiteralSeedHasNoProperties;
        const guarded_properties = guarded.properties orelse return error.GuardedSeedHasNoProperties;
        var literal_names: [zts.HandlerProperties.max_proven_specs]?[]const u8 = @splat(null);
        var guarded_names: [zts.HandlerProperties.max_proven_specs]?[]const u8 = @splat(null);
        const literal_count = literal_properties.provenSpecNames(&literal_names);
        const guarded_count = guarded_properties.provenSpecNames(&guarded_names);
        if (guarded_count != literal_count) {
            std.debug.print(
                "[standin-gate] guarded family {s} has {d} proven Properties; literal equivalent has {d}\n",
                .{ @tagName(family), guarded_count, literal_count },
            );
            return error.GuardChangedProperties;
        }
        for (guarded_names[0..guarded_count]) |maybe_name| {
            const name = maybe_name orelse return error.GuardedPropertyNameMissing;
            var existed = false;
            for (literal_names[0..literal_count]) |maybe_literal_name| {
                const literal_name = maybe_literal_name orelse continue;
                if (std.mem.eql(u8, name, literal_name)) existed = true;
            }
            if (!existed) {
                std.debug.print(
                    "[standin-gate] guarded family {s} changed proven Property set with {s}\n",
                    .{ @tagName(family), name },
                );
                return error.GuardChangedProperties;
            }
        }
        admitted = admitted.with(family);
    }

    // Floor: a loop over no capability seed reports every family covered by
    // vacuity, which is the shape this file exists to refuse.
    if (capability_seeds < 3) {
        std.debug.print(
            "[standin-gate] only {d} capability seeds; one per enabled family is the minimum\n",
            .{capability_seeds},
        );
        return error.CapabilitySeedsMissing;
    }

    inline for (@typeInfo(zts.guard_catalog.Family).@"enum".field_names) |field| {
        const family: zts.guard_catalog.Family = @fromBackingInt(@intCast(@backingInt(@field(zts.guard_catalog.Family, field))));
        const enabled = zts.guard_catalog.enabled_families.contains(family);
        if (enabled and !covered.contains(family)) {
            std.debug.print(
                "[standin-gate] guard family {s} is enabled with no seed the compiler rejects\n",
                .{field},
            );
            return error.EnabledFamilyHasNoSeed;
        }
        if (enabled and !admitted.contains(family)) {
            std.debug.print(
                "[standin-gate] guard family {s} is enabled with no positive guarded evidence\n",
                .{field},
            );
            return error.EnabledFamilyHasNoGuardedEvidence;
        }
    }

    std.debug.print(
        "[standin-gate] capability seeds {d}; enabled families {d} of {d} covered and property-preserving\n",
        .{ capability_seeds, @popCount(admitted.bits & zts.guard_catalog.enabled_families.bits), @popCount(zts.guard_catalog.enabled_families.bits) },
    );
}

/// Seeds whose bad draft introduces more than one new code. `prove` names
/// only the first, so each pin records the first code observed through it.
/// The simulator still confirms that the patch introduces the declared code.
const pinned_first_proof_codes = [_]struct { seed: []const u8, code: []const u8 }{
    .{ .seed = "ceiling-never-reached", .code = "ZTS306" },
    .{ .seed = "helper-breaks-property", .code = "ZTS500" },
};

pub fn pinnedFirstProofCode(seed_id: []const u8) ?[]const u8 {
    for (pinned_first_proof_codes) |pin| {
        if (std.mem.eql(u8, pin.seed, seed_id)) return pin.code;
    }
    return null;
}

test "stand-in gate: every defect seed reproduces its declared veto class through the production proof" {
    var pinned_first_seen: usize = 0;
    var checked_seeds: usize = 0;
    for (defect_seeds.seeds) |seed| {
        // Every verdict below comes from `aggregate_proof.prove`, the oracle the
        // loop uses, through `prove_probe`. A seed that carries project context
        // gets a workspace with `zttp.json`, `policy.json`, and `schema.sql`,
        // so the policy and the schema reach the proof the way a project's do.

        // The seed must be clean. The proof is differential: it rejects only a
        // diagnostic the baseline cannot account for. A seed already carrying
        // its own defect makes the defect pre-existing, the bad draft passes,
        // and the arm tests nothing while reporting a clean run. This is the
        // assertion that stops it.
        {
            var clean = try prove_probe.observe(testing.allocator, .{
                .baseline = null,
                .candidate = seed.seed_source,
                .policy_json = seed.policy_json,
                .sql_schema = seed.sql_schema,
            });
            defer clean.deinit(testing.allocator);
            // `accepted` alone is too weak: normalization rewrites a
            // canonical-band defect before the proof runs, so a baseline
            // carrying `let total = 1` would be accepted while being exactly the
            // pre-existing defect this check exists to refuse. A clean baseline
            // is one nothing had to rewrite.
            if (!clean.accepted or clean.salvaged(seed.seed_source)) {
                std.debug.print(
                    "[standin-gate] seed {s}: its baseline is not proof-clean (accepted={} rewrites={d} code={s})\n",
                    .{ seed.id, clean.accepted, clean.rewrite_count, clean.rejection_code orelse "none" },
                );
                return error.DefectSeedBaselineDirty;
            }
        }

        // The good draft must land, whatever the class. A salvage seed never
        // reaches it in the arm, and leaving it unchecked is how a class change
        // ships a broken second draft.
        {
            var good = try prove_probe.observe(testing.allocator, .{
                .baseline = seed.seed_source,
                .candidate = seed.good_draft,
                .policy_json = seed.policy_json,
                .sql_schema = seed.sql_schema,
            });
            defer good.deinit(testing.allocator);
            if (!good.accepted) {
                std.debug.print(
                    "[standin-gate] seed {s}: its good draft is rejected with {s}\n",
                    .{ seed.id, good.rejection_code orelse "none" },
                );
                return error.DefectSeedGoodDraftFails;
            }
        }

        // The bad draft, measured against the seed as baseline: this is what the
        // arm actually submits.
        var bad = try prove_probe.observe(testing.allocator, .{
            .baseline = seed.seed_source,
            .candidate = seed.bad_draft,
            .policy_json = seed.policy_json,
            .sql_schema = seed.sql_schema,
        });
        defer bad.deinit(testing.allocator);

        // What the bad draft introduces, read before the proof decides what to
        // do about it. The proof's own verdict cannot answer this for a
        // salvaged seed: normalization clears the diagnostic, so the code never
        // appears in a result that reads as a pass. `prove` also returns only
        // the first new code, never a count. Asking the simulator directly
        // keeps the claim "this draft introduces exactly this code" independent
        // of the outcome, which is the half the class switch below then checks.
        {
            var schema_dir: ?std.testing.TmpDir = null;
            defer if (schema_dir) |*dir| dir.cleanup();
            // `realPathFileAlloc` returns a sentinel-terminated slice; freeing it
            // as a plain `[]u8` drops the sentinel byte and trips the debug
            // allocator's size check.
            var schema_path_buf: ?[:0]u8 = null;
            defer if (schema_path_buf) |buf| testing.allocator.free(buf);
            if (seed.sql_schema) |schema_source| {
                schema_dir = std.testing.tmpDir(.{});
                try schema_dir.?.dir.writeFile(testing.io, .{ .sub_path = "schema.sql", .data = schema_source });
                schema_path_buf = try std.Io.Dir.realPathFileAlloc(schema_dir.?.dir, testing.io, "schema.sql", testing.allocator);
            }
            const schema_path: ?[]const u8 = schema_path_buf;

            var raw = try edit_simulate.simulate(testing.allocator, .{
                .file = "handler.ts",
                .content = seed.bad_draft,
                .before = seed.seed_source,
                .policy_source = seed.policy_json,
                .sql_schema_path = schema_path,
            });
            defer raw.deinit(testing.allocator);

            var introduced = false;
            for (raw.violations.items) |v| {
                if (v.introduced_by_patch and std.mem.eql(u8, v.code, seed.code)) introduced = true;
            }
            if (!introduced or raw.new_count == 0) {
                std.debug.print(
                    "[standin-gate] seed {s}: its bad draft does not introduce {s} ({d} new):\n",
                    .{ seed.id, seed.code, raw.new_count },
                );
                for (raw.violations.items) |v| {
                    std.debug.print("    {s} new={} {s}\n", .{ v.code, v.introduced_by_patch, v.message });
                }
                return error.DefectSeedCodeNotObserved;
            }

            // `prove` names only the first new diagnostic, and a draft may
            // introduce several. The rejection code must be one the simulator
            // saw the patch introduce; it need not be the seed's own code.
            if (bad.rejection_code) |proved| {
                var proved_introduced = false;
                for (raw.violations.items) |v| {
                    if (v.introduced_by_patch and std.mem.eql(u8, v.code, proved)) proved_introduced = true;
                }
                if (!proved_introduced) {
                    std.debug.print(
                        "[standin-gate] seed {s}: the proof rejected with {s}, which the patch does not introduce\n",
                        .{ seed.id, proved },
                    );
                    return error.DefectSeedProofCodeNotIntroduced;
                }
                const expected_first = pinnedFirstProofCode(seed.id) orelse seed.code;
                if (pinnedFirstProofCode(seed.id) != null) pinned_first_seen += 1;
                if (!std.mem.eql(u8, proved, expected_first)) {
                    std.debug.print(
                        "[standin-gate] seed {s}: the proof names {s} first; expected {s} (declared {s})\n",
                        .{ seed.id, proved, expected_first, seed.code },
                    );
                    return error.DefectSeedProofCodeMismatch;
                }
            }
        }

        checked_seeds += 1;
        switch (seed.class) {
            // Salvage is a positive claim, so it needs positive evidence rather
            // than the absence of a rejection: normalization must have produced
            // different bytes and named the rewrite it applied.
            .salvaged => {
                if (!bad.accepted or !bad.salvaged(seed.bad_draft)) {
                    std.debug.print(
                        "[standin-gate] seed {s} declares salvaged: accepted={} rewrites={d} code={s}\n",
                        .{ seed.id, bad.accepted, bad.rewrite_count, bad.rejection_code orelse "none" },
                    );
                    return error.DefectSeedNotSalvaged;
                }
            },
            // And a rejection must actually be one, for the declared code, with
            // nothing salvaged behind it. A seed that quietly starts being
            // salvaged would otherwise make the retry arm pass while never
            // retrying.
            .model_retry => {
                if (bad.accepted or bad.rewrite_count != 0) {
                    std.debug.print(
                        "[standin-gate] seed {s} declares model_retry: accepted={} code={s} rewrites={d}\n",
                        .{ seed.id, bad.accepted, bad.rejection_code orelse "none", bad.rewrite_count },
                    );
                    return error.DefectSeedNotRejected;
                }
            },
            .compiler_repair => {
                if (bad.accepted or bad.rewrite_count != 0) {
                    std.debug.print(
                        "[standin-gate] seed {s} declares compiler_repair: accepted={} code={s} rewrites={d}\n",
                        .{ seed.id, bad.accepted, bad.rejection_code orelse "none", bad.rewrite_count },
                    );
                    return error.DefectSeedNotRejected;
                }

                var candidate = try pi_goal_candidate.candidateFromSource(
                    testing.allocator,
                    seed.bad_draft,
                    "handler.ts",
                    &.{},
                    4,
                );
                defer candidate.deinit(testing.allocator);
                if (!candidate.verified()) {
                    std.debug.print(
                        "[standin-gate] seed {s} declares compiler_repair: candidate reason={s}\n",
                        .{ seed.id, candidate.reason },
                    );
                    return error.DefectSeedNotCompilerRepairable;
                }
                try testing.expectEqualStrings(seed.good_draft, candidate.proposed_content.?);

                var repaired = try prove_probe.observe(testing.allocator, .{
                    .baseline = seed.seed_source,
                    .candidate = candidate.proposed_content.?,
                    .policy_json = seed.policy_json,
                    .sql_schema = seed.sql_schema,
                });
                defer repaired.deinit(testing.allocator);
                if (!repaired.accepted) {
                    return error.CompilerRepairCandidateFailsBindingVeto;
                }
            },
        }
    }

    // A pin that no seed reaches is stale and hides nothing; fail on it.
    try testing.expectEqual(pinned_first_proof_codes.len, pinned_first_seen);

    // Floor: the loop counts a seed after its baseline, drafts, and proof checks.
    // The count must equal the table and the 60 seeds that exist today, so a
    // seed dropped from the table or skipped inside the loop fails here.
    try testing.expectEqual(defect_seeds.seeds.len, checked_seeds);
    try testing.expect(checked_seeds >= 60);

    std.debug.print(
        "[standin-gate] veto classes {d}/{d} seeds reproduce their declaration\n",
        .{ defect_seeds.seeds.len, defect_seeds.seeds.len },
    );

    // The repair table's `.status = .implemented` is an assertion that something
    // actually discharges an intent, and nothing tested it end to end. These
    // seeds do, from the outcome side: a code whose intent is implemented is one
    // the canonicalizer rewrites, which is exactly what `salvaged` means, and a
    // code whose intent is planned or absent has nothing to rewrite it. Measured
    // across all 16 seeds before it was written down, and it holds in both
    // directions with no exception.
    //
    // A repair that lands without its status moving, or a status that claims
    // more than it delivers, breaks this and is named here rather than
    // discovered later as a rule the corpus mysteriously never salvages.
    {
        var implemented_seeds: usize = 0;
        var unimplemented_seeds: usize = 0;
        for (defect_seeds.seeds) |seed| {
            const rule = zts.PolicyCatalog.findByCode(seed.code) orelse continue;
            const intent = rule.repair orelse {
                unimplemented_seeds += 1;
                if (seed.class == .salvaged) {
                    std.debug.print(
                        "[standin-gate] seed {s} ({s}) is salvaged but its rule declares no repair intent\n",
                        .{ seed.id, seed.code },
                    );
                    return error.SalvagedWithoutRepairIntent;
                }
                continue;
            };
            const implemented = zts.PolicyCatalog.repairIsImplemented(intent);
            if (implemented) implemented_seeds += 1 else unimplemented_seeds += 1;
            if (implemented != (seed.class == .salvaged)) {
                std.debug.print(
                    "[standin-gate] seed {s} ({s}): repair intent {s} implemented={} but the seed is {s}\n",
                    .{
                        seed.id,
                        seed.code,
                        @tagName(intent),
                        implemented,
                        @tagName(seed.class),
                    },
                );
                return error.RepairStatusDisagreesWithVetoClass;
            }
        }
        // Floors: one side empty would make the other direction vacuous.
        try testing.expect(implemented_seeds > 0);
        try testing.expect(unimplemented_seeds > 0);
        std.debug.print(
            "[standin-gate] repair status agrees with veto class for {d} implemented and {d} unimplemented seeds\n",
            .{ implemented_seeds, unimplemented_seeds },
        );
    }

    // The publishable figure, emitted only here and only after every assertion
    // above passed, so the marker means "these rules were observed firing"
    // rather than "this table lists them". `scripts/update-coverage.sh` lifts
    // it; `scripts/check-convergence-emitter.sh` holds it to this one producer.
    //
    // Deliberately not routed through `scripts/extract-evidence-marker.py`:
    // that validates a complete publishable *model run* and requires a runId,
    // provider, model and the identity hashes. This is a claim about the
    // compiler with no model in it, and borrowing that schema would dress it up
    // as something it is not.
    {
        var codes: std.ArrayList([]const u8) = .empty;
        defer codes.deinit(testing.allocator);
        for (defect_seeds.seeds) |seed| {
            if (zts.PolicyCatalog.findByCode(seed.code) == null) continue;
            var seen = false;
            for (codes.items) |existing| {
                if (std.mem.eql(u8, existing, seed.code)) seen = true;
            }
            if (!seen) try codes.append(testing.allocator, seed.code);
        }
        std.mem.sort([]const u8, codes.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);

        // Floor: an emptied seed table would otherwise publish "0 of 72
        // verified" as though that were a measurement rather than a broken run.
        try testing.expect(codes.items.len > 0);

        // Every advertised rule the seeds do not verify must be accounted for.
        //
        // The verified count alone leaves the remainder unexplained, and a
        // reader fills that in with "nobody has written those seeds yet". For
        // most of the remainder that is false: the code names a diagnostic
        // nothing in the tree ever constructs, so no draft can trip it and no
        // corpus draw can either. Publishing 53 of 72 without saying which of
        // the other 19 are unwritten and which are unreachable invites the
        // wrong reading of both halves.
        //
        // Enforced in both directions. An advertised rule that is neither
        // seeded nor listed fails, so the remainder can never grow silently;
        // and a listed code a seed now verifies fails, so closing a gap forces
        // the row out instead of leaving a stale claim behind.
        var unseeded = try parseUnseededAllow(testing.allocator);
        defer unseeded.deinit(testing.allocator);

        // Floors. Both checks below are set differences, and an empty input on
        // either side satisfies one of them while proving nothing.
        //
        // Both numbers moved when the registry shrank from 72 rules to 59 and
        // the list from nineteen rows to one. They are backstops against an
        // emptied input, not targets: the list is meant to keep shrinking, and
        // a floor set just under today's count would fail the next time it
        // does. One row still proves the file parses and is read.
        try testing.expect(unseeded.rows.items.len >= 1);
        try testing.expect(zts.PolicyCatalog.rules().len >= 40);

        for (zts.PolicyCatalog.rules()) |rule| {
            var seeded = false;
            for (codes.items) |code| {
                if (std.mem.eql(u8, code, rule.code)) seeded = true;
            }
            if (seeded) continue;
            if (unseeded.find(rule.code) == null) {
                std.debug.print(
                    "[standin-gate] {s} is advertised, no seed verifies it, and" ++
                        " scripts/unseeded-rules.allow does not say why\n",
                    .{rule.code},
                );
                return error.UnaccountedAdvertisedRule;
            }
        }

        for (unseeded.rows.items) |row| {
            if (zts.PolicyCatalog.findByCode(row.code) == null) {
                std.debug.print(
                    "[standin-gate] scripts/unseeded-rules.allow lists {s}," ++
                        " which is not an advertised rule\n",
                    .{row.code},
                );
                return error.UnseededRowIsNotARule;
            }
            for (codes.items) |code| {
                if (std.mem.eql(u8, code, row.code)) {
                    std.debug.print(
                        "[standin-gate] {s} is verified by a seed, so its row in" ++
                            " scripts/unseeded-rules.allow is stale; delete the row\n",
                        .{row.code},
                    );
                    return error.StaleUnseededRow;
                }
            }
        }

        std.debug.print(
            "[standin-gate] rule accounting {d} advertised = {d} seed-verified + {d} accounted unseeded\n",
            .{ zts.PolicyCatalog.rules().len, codes.items.len, unseeded.rows.items.len },
        );

        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();
        try std.json.Stringify.value(.{
            .seedsTotal = defect_seeds.seeds.len,
            .rulesTotal = zts.PolicyCatalog.rules().len,
            .verifiedRules = codes.items.len,
            .verified = codes.items,
            .unseeded = unseeded.rows.items,
        }, .{}, &buf.writer);
        std.debug.print("[seed-coverage] {s}\n", .{buf.written()});
    }
}

/// One row of `scripts/unseeded-rules.allow`: an advertised rule no seed
/// verifies, and the slug naming what would have to change before one could.
const UnseededRow = struct {
    code: []const u8,
    reason: []const u8,
};

const UnseededAllow = struct {
    rows: std.ArrayList(UnseededRow),

    fn deinit(self: *UnseededAllow, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
    }

    fn find(self: *const UnseededAllow, code: []const u8) ?UnseededRow {
        for (self.rows.items) |row| {
            if (std.mem.eql(u8, row.code, code)) return row;
        }
        return null;
    }
};

/// Parse the allowlist. Slices point into the embedded file, which outlives
/// every caller, so the rows own nothing.
///
/// A malformed row is a hard error rather than a skip: a typo that silently
/// dropped a row would let an unaccounted rule pass as accounted, which is the
/// one thing this list exists to prevent.
fn parseUnseededAllow(allocator: std.mem.Allocator) !UnseededAllow {
    var rows: std.ArrayList(UnseededRow) = .empty;
    errdefer rows.deinit(allocator);

    var lines = std.mem.splitScalar(u8, unseeded_rules.contents, '\n');
    while (lines.next()) |raw| {
        const body = if (std.mem.findScalar(u8, raw, '#')) |hash| raw[0..hash] else raw;
        const line = std.mem.trim(u8, body, " \t\r");
        if (line.len == 0) continue;

        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const code = fields.next() orelse return error.MalformedUnseededRow;
        const reason = fields.next() orelse return error.MalformedUnseededRow;
        if (fields.next() != null) return error.MalformedUnseededRow;

        for (rows.items) |existing| {
            if (std.mem.eql(u8, existing.code, code)) return error.DuplicateUnseededRow;
        }
        try rows.append(allocator, .{ .code = code, .reason = reason });
    }

    return .{ .rows = rows };
}
