//! Host-side test roots for the tools and pi packages, and the explicit
//! real-model MLX gate.

const std = @import("std");
const Context = @import("Context.zig");
const proof_gates = @import("proof_gates.zig");

pub const HostTestRoot = struct {
    /// Which package owns the root source file.
    owner: enum { tools, pi },
    src: []const u8,
    step: []const u8,
    desc: []const u8,
    /// `edit_simulate.zig` and the machine commands resolve the project SQL
    /// schema through the shared project_config module.
    project_config: bool = false,
    /// The pi roots consume the shared tool cores through named modules
    /// rather than relative imports, so their file graphs stay disjoint.
    pi_modules: bool = false,
    standin_only: bool = false,
    needs_install: bool = false,
    /// Focused subsets remain callable; their enclosing root runs in the aggregate.
    aggregate: bool = true,
};

// Host-side test roots for the tools and pi packages. Roots that differ only
// in source file, step name, description, and which extra modules they
// import, so they are declared as data and built in one loop.
//
// Several exist because their file is only reached through a *named module*
// (`zts_cli`), which is never an addTest root, so no other suite collects
// their `test {}` blocks. Rooting at the file directly is the only way they
// run at all; see the `collected_via_named_module` note on each entry.
const host_test_roots = [_]HostTestRoot{
    // The CHECK suite runs once in the aggregate. Its root imports the
    // precompiler, and callers of the precompiler do not collect this suite.
    .{ .owner = .tools, .src = "src/precompile_check_tests.zig", .step = "test-precompile", .desc = "Run precompile tool tests", .project_config = true },
    // collected_via_named_module: canonicalize.zig is reached only through
    // the `zts_cli` module, so this root is what runs its tests.
    .{ .owner = .tools, .src = "src/canonicalize.zig", .step = "test-canonicalize", .desc = "Run canonicalize/normalize tool tests", .project_config = true, .aggregate = false },
    .{ .owner = .tools, .src = "src/expert.zig", .step = "test-expert", .desc = "Run zts expert v1 contract tripwires", .project_config = true },
    // collected_via_named_module: zts_cli.zig and the command files it
    // imports (describe_rule.zig, search_rules.zig, ...) are reached only
    // through the `zts_cli` module. Same rationale as canonicalize.
    .{ .owner = .tools, .src = "src/zts_cli.zig", .step = "test-zts-cli", .desc = "Run analyzer dispatch + machine-command module tests", .project_config = true },
    .{ .owner = .tools, .src = "src/deploy_manifest.zig", .step = "test-deploy-manifest", .desc = "Run proven-facts extraction tests" },
    // collected_via_named_module: agent_identity.zig is re-exported by
    // zts_cli.zig but not yet referenced by any analyzed code, and Zig only
    // collects tests from files it analyzes - so the `zts_cli` root runs
    // none of them. Its own root does. Same rationale as canonicalize.
    .{ .owner = .tools, .src = "src/agent_identity.zig", .step = "test-agent-identity", .desc = "Run v2 agent protocol identity primitive tests" },
    // collected_via_named_module: same as agent_identity - nothing analyzed
    // references it yet, so only its own root runs its tests.
    .{ .owner = .tools, .src = "src/module_graph_record.zig", .step = "test-module-graph-record", .desc = "Run v2 resolved module graph and digest tests" },
    .{ .owner = .tools, .src = "src/agent_protocol.zig", .step = "test-agent-protocol", .desc = "Run v2 agent protocol envelope tests", .project_config = true },
    // Audited 2026-07-31: these eight files carry tests that no root
    // collected, so none had ever run. Zig collects tests only from files a
    // root analyzes, and a file reached solely through a named module - or
    // through an unreferenced re-export - is not analyzed. Verified by
    // planting a failing test in every tools file and recording which ones
    // the aggregate suite reported.
    //
    // The same audit ran over zts, runtime, and pi on 2026-07-31: every file
    // that carries tests is collected. `runtime/src/zruntime_tests.zig` is
    // collected by `zig build test-zruntime` and the rest by `zig build test`.
    // No new root is needed there: those three packages reach their files through
    // analyzed imports, not through named modules the way tools does.
    .{ .owner = .tools, .src = "src/module_audit.zig", .step = "test-module-audit", .desc = "Run module-contract audit tests", .project_config = true },
    .{ .owner = .tools, .src = "src/verify_paths_core.zig", .step = "test-verify-paths-core", .desc = "Run behavior-path verification core tests", .project_config = true },
    .{ .owner = .tools, .src = "src/project_config.zig", .step = "test-project-config", .desc = "Run project config discovery tests" },
    .{ .owner = .tools, .src = "src/instruction_counter.zig", .step = "test-instruction-counter", .desc = "Run retired-instruction counter tests" },
    .{ .owner = .pi, .src = "src/tests.zig", .step = "test-expert-app", .desc = "Run zts expert in-process app tests", .project_config = true, .pi_modules = true, .needs_install = true },
    // Focused subset covering only the record/replay layer: runs offline,
    // never needs an API key, and does not transitively pull in the
    // tools/skills tests, so it stays fast.
    .{ .owner = .pi, .src = "src/cassette_tests.zig", .step = "test-cassette", .desc = "Run pi provider cassette harness tests (offline)", .project_config = true, .pi_modules = true, .aggregate = false },
    .{ .owner = .pi, .src = "src/recorder_smoke_tests.zig", .step = "test-recorder-smoke", .desc = "Run provider-free recorder capture and replay smoke test", .project_config = true, .pi_modules = true },
    .{ .owner = .pi, .src = "src/simulator_tests.zig", .step = "test-simulator", .desc = "Run fail-closed full-flow simulator tests (offline)", .project_config = true, .pi_modules = true, .aggregate = false, .needs_install = true },
    .{ .owner = .pi, .src = "src/standin_tests.zig", .step = "test-standin", .desc = "Run the deterministic stand-in through the real expert loop", .project_config = true, .pi_modules = true, .standin_only = true },
};

pub const Result = struct {
    /// The roots selected for aggregate execution, in table order.
    runs: []*std.Build.Step.Run,
};

/// Build every root in `host_test_roots` and the MLX gate.
pub fn add(ctx: Context, gates: proof_gates.Result) Result {
    const b = ctx.b;
    const optimize = ctx.optimize;
    const residual_guards_drift_step = gates.residual_guards_drift_step;

    // The accounting list for advertised rules that no seed trips; the record
    // docs/evidence.json lists the rules that the replay leaves untripped. Kept as
    // a text file rather than a Zig table so it reads like the repository's
    // other allowlists.
    const unseeded_rules = b.addOptions();
    unseeded_rules.addOption(
        []const u8,
        "contents",
        @embedFile("../scripts/unseeded-rules.allow"),
    );

    const evidence_publish = b.option(bool, "evidence-publish", "Rerun the expert replay and write docs/evidence.json") orelse false;
    const evidence_options = b.addOptions();
    evidence_options.addOption(bool, "publish", evidence_publish);

    var host_test_runs: [host_test_roots.len]*std.Build.Step.Run = undefined;
    var aggregate_runs: std.ArrayList(*std.Build.Step.Run) = .empty;
    for (host_test_roots, 0..) |root, i| {
        const step = b.step(root.step, root.desc);
        const expert_app = std.mem.eql(u8, root.step, "test-expert-app");
        if (expert_app and evidence_publish and ctx.test_filters.len != 0) {
            step.dependOn(&b.addFail("test-expert-app rejects -Dtest-filter with -Devidence-publish=true").step);
            continue;
        }

        const owner_dep = switch (root.owner) {
            .tools => ctx.tools_dep,
            .pi => ctx.pi_dep,
        };
        const tests = ctx.addTest(.{
            .filters = if (root.standin_only) &.{"stand-in"} else ctx.test_filters,
            .root_module = b.createModule(.{
                .root_source_file = owner_dep.path(root.src),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        tests.root_module.addImport("zts", ctx.zts_host_mod);
        // The acceptance kernel is a leaf and takes no options, so wiring it
        // into every host root costs nothing and keeps the table free of a flag
        // that would need updating each time a file starts naming it.
        tests.root_module.addImport("zttp_proof_checker", ctx.proofCheckerHostMod());
        if (root.project_config) tests.root_module.addImport("project_config", ctx.project_config_host_mod);
        if (root.pi_modules) {
            tests.root_module.addImport("zts_cli", ctx.pi_zts_cli_host_mod);
        }
        if (root.standin_only) tests.root_module.addOptions("unseeded_rules", unseeded_rules);
        host_test_runs[i] = ctx.addRunTest(tests);
        if (root.aggregate) aggregate_runs.append(b.allocator, host_test_runs[i]) catch @panic("OOM");
        if (root.needs_install) {
            host_test_runs[i].step.dependOn(b.getInstallStep());
        }
        // The expert replay takes its write mode from the compiled option
        // `evidence_options.publish`, so the mode is part of the test binary
        // and the run cache keys on it. The replay compares docs/evidence.json,
        // so outside write mode that file is a run input: a change to the
        // record reruns a cached replay. Write mode has side effects, and the
        // file does not exist before the first write, so it takes no file input.
        // An absent record is not an input either: the cache check would fail
        // on it before the replay prints the command that writes it. The
        // configure step repeats when a file appears in or leaves `docs/`.
        if (expert_app) {
            const zttp_bin = b.graph.path(.install_bin, "zttp");
            // Resolve the path when generating options. Read the executable
            // after installation, as an input to the test run.
            evidence_options.addOptionPathUntracked("zttp_bin", zttp_bin);
            tests.root_module.addOptions("evidence_options", evidence_options);
            host_test_runs[i].addFileInput(zttp_bin);
            if (evidence_publish) {
                host_test_runs[i].has_side_effects = true;
            } else {
                b.dependOnDirectoryMetadata(b.path("docs"));
                if (b.root.access(b.graph.io, "docs/evidence.json", .{})) |_| {
                    host_test_runs[i].addFileInput(b.path("docs/evidence.json"));
                } else |_| {}
            }
        }
        step.dependOn(&host_test_runs[i].step);
        // The residual gate's source comparison is useful only if its
        // behavioral evidence compiles and runs. Keep that dependency on the
        // named gate so a broken probe cannot be reported as guard agreement.
        if (root.standin_only) residual_guards_drift_step.dependOn(&host_test_runs[i].step);
    }

    // Explicit real-model gate. It is intentionally absent from the aggregate
    // test step because zttp never manages the developer's MLX server.
    const mlx_e2e_tests = ctx.addTest(.{
        .filters = &.{"local MLX expert flow"},
        .root_module = b.createModule(.{
            .root_source_file = ctx.pi_host_dep.path("src/mlx_e2e_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
        }),
        .test_runner = .{
            .path = ctx.pi_host_dep.path("src/mlx_e2e_runner.zig"),
            .mode = .simple,
        },
    });
    mlx_e2e_tests.root_module.addImport("zts", ctx.zts_host_mod);
    mlx_e2e_tests.root_module.addImport("project_config", ctx.project_config_host_mod);
    mlx_e2e_tests.root_module.addImport("zts_cli", ctx.pi_zts_cli_host_mod);
    const run_mlx_e2e_tests = ctx.addRunTest(mlx_e2e_tests);
    const mlx_e2e_step = b.step("test-expert-mlx-e2e", "Run the real local MLX expert flow");
    mlx_e2e_step.dependOn(&run_mlx_e2e_tests.step);

    return .{
        .runs = aggregate_runs.toOwnedSlice(b.allocator) catch @panic("OOM"),
    };
}
