//! Gates over the acceptance kernel and the proof boundary: mutation probes,
//! kernel purity, the trusted-boundary ratchet, and residual guards.

const std = @import("std");
const Context = @import("Context.zig");
const tooling = @import("tooling.zig");

pub const Result = struct {
    proof_checker_purity: *std.Build.Step.Run,
    script_reachability: *std.Build.Step.Run,
    diagnostic_producers: *std.Build.Step.Run,
    proof_ratchet_drift: *std.Build.Step.Run,
    residual_guards_drift: *std.Build.Step.Run,
    residual_guards_drift_step: *std.Build.Step,
    run_proof_ratchet_tests: *std.Build.Step.Run,
    run_proof_checker_mutants_tests: *std.Build.Step.Run,
    run_analyzer_mutants_tests: *std.Build.Step.Run,
};

pub fn add(ctx: Context, tools: tooling.Result) Result {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const tools_dep = ctx.tools_dep;

    // Probe committed single-point mutations against a private copy of the
    // working tree. This gate is explicit because each row needs a fresh Zig
    // cache and the current suite has survivors that Phase 0 must pin.
    const proof_checker_mutants_mod = b.createModule(.{
        .root_source_file = tools_dep.path("src/proof_checker_mutants.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    const proof_checker_mutants_exe = b.addExecutable(.{
        .name = "proof-checker-mutants",
        .root_module = proof_checker_mutants_mod,
    });
    const proof_checker_mutants_cmd = b.addRunArtifact(proof_checker_mutants_exe);
    proof_checker_mutants_cmd.addArg(b.graph.zig_exe);
    proof_checker_mutants_cmd.addDirectoryArg(ctx.proof_checker_dep.path(""));
    proof_checker_mutants_cmd.addFileArg(tools_dep.path("src/proof_checker_mutants.zon"));
    proof_checker_mutants_cmd.has_side_effects = true;
    const proof_checker_mutants_step = b.step("test-proof-checker-mutants", "Run the committed mutants against the acceptance kernel suite");
    proof_checker_mutants_step.dependOn(&proof_checker_mutants_cmd.step);

    // The analyzer table runs each mutation in a private source copy.
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const default_workers = @max(1, @min(cpu_count / 4, 4));
    const analyzer_workers = b.option(
        usize,
        "analyzer-mutant-workers",
        "Number of workers for the analyzer mutation table (1 to 4)",
    ) orelse default_workers;
    const analyzer_mutants_mod = b.createModule(.{
        .root_source_file = tools_dep.path("src/analyzer_mutants.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    const analyzer_mutants_exe = b.addExecutable(.{
        .name = "analyzer-mutants",
        .root_module = analyzer_mutants_mod,
    });
    const analyzer_mutants_cmd = b.addRunArtifact(analyzer_mutants_exe);
    analyzer_mutants_cmd.addArg(b.graph.zig_exe);
    analyzer_mutants_cmd.addDirectoryArg(b.path("."));
    analyzer_mutants_cmd.addFileArg(tools_dep.path("src/analyzer_mutants.zon"));
    analyzer_mutants_cmd.addArg(b.fmt("{d}", .{analyzer_workers}));
    analyzer_mutants_cmd.has_side_effects = true;
    const analyzer_mutants_step = b.step("test-analyzer-mutants", "Run the committed mutants against the analyzer, precompile, runtime, and expert-app test suites");
    analyzer_mutants_step.dependOn(&analyzer_mutants_cmd.step);

    // The precompile table runs after the analyzer table: both copy the repository
    // and run `zig build`, so they never run at the same time.
    const precompile_mutants_cmd = b.addRunArtifact(analyzer_mutants_exe);
    precompile_mutants_cmd.addArg(b.graph.zig_exe);
    precompile_mutants_cmd.addDirectoryArg(b.path("."));
    precompile_mutants_cmd.addFileArg(tools_dep.path("src/precompile_mutants.zon"));
    precompile_mutants_cmd.has_side_effects = true;
    precompile_mutants_cmd.step.dependOn(&analyzer_mutants_cmd.step);
    analyzer_mutants_step.dependOn(&precompile_mutants_cmd.step);

    // The runtime table runs after the precompile table, for the same reason.
    const runtime_mutants_cmd = b.addRunArtifact(analyzer_mutants_exe);
    runtime_mutants_cmd.addArg(b.graph.zig_exe);
    runtime_mutants_cmd.addDirectoryArg(b.path("."));
    runtime_mutants_cmd.addFileArg(tools_dep.path("src/runtime_mutants.zon"));
    runtime_mutants_cmd.has_side_effects = true;
    runtime_mutants_cmd.step.dependOn(&precompile_mutants_cmd.step);
    analyzer_mutants_step.dependOn(&runtime_mutants_cmd.step);

    // The two runners' own parser tests run in the aggregate, because the
    // manual steps above run the runners, not their tests.
    const run_proof_checker_mutants_tests = ctx.addRunTest(ctx.addTest(.{
        .root_module = proof_checker_mutants_mod,
    }));
    const run_analyzer_mutants_tests = ctx.addRunTest(ctx.addTest(.{
        .root_module = analyzer_mutants_mod,
    }));

    // The kernel's own floor: the suite above reports a pass whether it
    // collected two hundred tests or none, so a separate gate asserts the
    // corpus is non-empty and the package still imports nothing.
    // The native graph gate reads the kernel files at run time, so the run is never cached.
    const proof_checker_purity = ctx.b.addRunArtifact(tools.zts_graph_gate_exe);
    proof_checker_purity.addArg("kernel-leaf");
    proof_checker_purity.setCwd(ctx.b.path("."));
    proof_checker_purity.has_side_effects = true;
    const proof_checker_purity_step = ctx.b.step("test-proof-checker-purity", "Check the acceptance kernel is a leaf with a non-empty suite");
    proof_checker_purity_step.dependOn(&proof_checker_purity.step);

    // Check every script in scripts/ is invoked by something or declared manual.
    const script_reachability = b.addRunArtifact(tools.repo_gate_exe);
    script_reachability.addArgs(&.{ "script-reachability", "--git-scripts" });
    script_reachability.setCwd(b.path("."));
    script_reachability.has_side_effects = true;
    const script_reachability_step = b.step("test-script-reachability", "Check every script in scripts/ is invoked or declared manual");
    script_reachability_step.dependOn(&script_reachability.step);

    // Every advertised diagnostic variant must have a construction site. The
    // rule-coverage gate in packages/pi keys on `rule.code`, so a dead variant
    // sharing a code with a live producer is permanently satisfied and cannot
    // be reported - three did exactly that.
    const diagnostic_producers = ctx.addGate(&.{ "bash", "scripts/check-diagnostic-producers.sh" }, "test-diagnostic-producers", "Check every advertised diagnostic variant has a producer");
    diagnostic_producers.run.has_side_effects = true;

    // The published trusted boundary against the one the kernel implements.
    const proof_ratchet_drift = ctx.addGate(&.{ "bash", "scripts/check-proof-ratchet.sh" }, "test-proof-ratchet-drift", "Check the published trusted boundary against the kernel");
    proof_ratchet_drift.run.has_side_effects = true;

    // The residual-guard boundary: consumer catalog, compiler mirror, enabled
    // families, measured conversions, and published documentation.
    const residual_guards_drift = ctx.addGate(&.{ "bash", "scripts/check-residual-guards.sh" }, "test-residual-guards-drift", "Check residual guard catalogs, evidence, and docs");
    const residual_extract_mod = b.createModule(.{
        .root_source_file = b.path("scripts/residual_guard_extract.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    residual_extract_mod.addImport("residual", b.createModule(.{
        .root_source_file = b.path("packages/proof-checker/src/residual.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }));
    residual_extract_mod.addImport("guard_catalog", b.createModule(.{
        .root_source_file = b.path("packages/zts/src/guard_catalog.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    }));
    const residual_extract = b.addExecutable(.{ .name = "residual-guard-extract", .root_module = residual_extract_mod });
    const residual_extract_tests = ctx.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("scripts/residual_guard_extract.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{
                    .name = "residual",
                    .module = b.createModule(.{
                        .root_source_file = b.path("packages/proof-checker/src/residual.zig"),
                        .target = b.graph.host,
                        .optimize = optimize,
                    }),
                },
                .{
                    .name = "guard_catalog",
                    .module = b.createModule(.{
                        .root_source_file = b.path("packages/zts/src/guard_catalog.zig"),
                        .target = b.graph.host,
                        .optimize = optimize,
                    }),
                },
            },
        }),
    });
    const run_residual_extract_tests = ctx.addRunTest(residual_extract_tests);
    residual_guards_drift.run.step.dependOn(&run_residual_extract_tests.step);
    residual_guards_drift.run.addArtifactArg(residual_extract);
    residual_guards_drift.run.has_side_effects = true;

    // The trusted-boundary ratchet. Rooted at its own file because nothing in
    // the product imports it: it is a corpus plus assertions, and a file no
    // analyzed root reaches contributes no tests.
    const proof_ratchet_tests = ctx.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = ctx.runtime_dep.path("src/proof_ratchet.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zts", .module = ctx.zts_dep.module("zts") },
                .{ .name = "zts_cli", .module = ctx.zts_cli_mod },
                .{ .name = "zttp_proof_checker", .module = ctx.proofCheckerMod() },
                .{ .name = "project_config", .module = ctx.project_config_mod },
            },
        }),
    });
    const run_proof_ratchet_tests = ctx.addRunTest(proof_ratchet_tests);
    const proof_ratchet_step = b.step("test-proof-ratchet", "Check the disclosed trusted boundary against what the kernel re-derives");
    proof_ratchet_step.dependOn(&run_proof_ratchet_tests.step);

    return .{
        .proof_checker_purity = proof_checker_purity,
        .script_reachability = script_reachability,
        .diagnostic_producers = diagnostic_producers.run,
        .proof_ratchet_drift = proof_ratchet_drift.run,
        .residual_guards_drift = residual_guards_drift.run,
        .residual_guards_drift_step = residual_guards_drift.step,
        .run_proof_ratchet_tests = run_proof_ratchet_tests,
        .run_proof_checker_mutants_tests = run_proof_checker_mutants_tests,
        .run_analyzer_mutants_tests = run_analyzer_mutants_tests,
    };
}
