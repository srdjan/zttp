//! Repository-only executables and their tests: the release passport, the
//! branch metric, native gates, and the reach measurement. None of them is
//! installed.

const std = @import("std");
const Context = @import("Context.zig");

pub const Result = struct {
    repo_gate_exe: *std.Build.Step.Compile,
    zts_graph_gate_exe: *std.Build.Step.Compile,
    native_gate_test_step: *std.Build.Step,
    run_release_check_tests: *std.Build.Step.Run,
    production_branch_metric_test_step: *std.Build.Step,
};

pub fn add(ctx: Context) Result {
    const b = ctx.b;
    const optimize = ctx.optimize;
    const zts_host_mod = ctx.zts_host_mod;

    // The one checker for scripts/release.sh. The gate command and the release
    // passport both import it, so it is a module of its own.
    const release_script_mod = b.createModule(.{
        .root_source_file = b.path("tooling/release_script.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const repo_gate_mod = b.createModule(.{
        .root_source_file = b.path("tooling/repo_gate.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    repo_gate_mod.addImport("release_script", release_script_mod);
    const repo_gate_exe = b.addExecutable(.{ .name = "repo-gate", .root_module = repo_gate_mod });
    const repo_gate_tests = ctx.addTest(.{ .root_module = repo_gate_mod });
    const run_repo_gate_tests = ctx.addRunTest(repo_gate_tests);
    const run_release_script_tests = ctx.addRunTest(ctx.addTest(.{ .root_module = release_script_mod }));
    const graph_gate_mod = b.createModule(.{
        .root_source_file = b.path("tooling/zts_graph_gate.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const zts_graph_gate_exe = b.addExecutable(.{ .name = "zts-graph-gate", .root_module = graph_gate_mod });
    const graph_gate_tests = ctx.addTest(.{ .root_module = graph_gate_mod });
    const run_graph_gate_tests = ctx.addRunTest(graph_gate_tests);
    const production_branch_metric_mod = b.createModule(.{
        .root_source_file = b.path("tooling/production_branch_metric.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const production_branch_metric_exe = b.addExecutable(.{
        .name = "production-branch-metric",
        .root_module = production_branch_metric_mod,
    });
    const native_gate_test_step = b.step("test-native-gates", "Run native repository gate tests");
    native_gate_test_step.dependOn(&run_repo_gate_tests.step);
    native_gate_test_step.dependOn(&run_release_script_tests.step);
    native_gate_test_step.dependOn(&run_graph_gate_tests.step);

    // Separate gate processes inherit the same redirected stdout descriptor.
    // A positional writer would erase the prefix or the preceding verdict.
    const stream_probe = b.addSystemCommand(&.{
        "/bin/sh",                  "-c",
        \\set -eu
        \\probe_file=$(mktemp)
        \\trap 'rm -f "$probe_file"' EXIT
        \\{ printf 'native gate prefix\n'; "$1" release-workflow scripts/release.sh; "$2" layering; } > "$probe_file"
        \\test "$(head -n 1 "$probe_file")" = 'native gate prefix'
        \\test "$(grep -c '^release script: ' "$probe_file")" -eq 1
        \\test "$(grep -c '^zts layering: OK ' "$probe_file")" -eq 1
        \\{ printf 'metric prefix\n'; "$3" build.zig; } > "$probe_file"
        \\test "$(head -n 1 "$probe_file")" = 'metric prefix'
        \\test "$(grep -c '^production_branch_metric ' "$probe_file")" -eq 1
        \\printf 'native gate stream probe: earlier output and all verdicts preserved\n'
        ,
        "native-gate-stream-probe",
    });
    stream_probe.addArtifactArg(repo_gate_exe);
    stream_probe.addArtifactArg(zts_graph_gate_exe);
    stream_probe.addArtifactArg(production_branch_metric_exe);
    stream_probe.setCwd(b.path("."));
    stream_probe.has_side_effects = true;
    native_gate_test_step.dependOn(&stream_probe.step);

    const routes_mod = b.createModule(.{ .root_source_file = b.path("tooling/verification_routes.zig"), .target = b.graph.host, .optimize = optimize });
    const route_tests = ctx.addTest(.{ .root_module = routes_mod });
    const run_route_tests = ctx.addRunTest(route_tests);
    run_route_tests.setCwd(b.path("."));
    run_route_tests.setEnvironmentVariable("ZTTP_ZIG_EXE", b.graph.zig_exe);
    native_gate_test_step.dependOn(&run_route_tests.step);
    const verify_exe = b.addExecutable(.{
        .name = "verify",
        .root_module = b.createModule(.{ .root_source_file = b.path("tooling/verify.zig"), .target = b.graph.host, .optimize = optimize }),
    });
    const verify_run = b.addRunArtifact(verify_exe);
    verify_run.addArg(b.graph.zig_exe);
    verify_run.setCwd(b.path("."));
    verify_run.has_side_effects = true;
    verify_run.addPassthruArgs();
    b.step("verify", "Run the sequential local verification driver").dependOn(&verify_run.step);

    // Release-readiness passport: repository tooling, deliberately not part of
    // any installed binary. It reads this repository's own files, so it means
    // nothing inside a user project; it shipped as `zttp doctor --release`
    // until it moved to tooling/.
    const release_check_mod = b.createModule(.{
        .root_source_file = b.path("tooling/release_check.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    release_check_mod.addImport("zts", zts_host_mod);
    release_check_mod.addImport("release_script", release_script_mod);
    const release_check_exe = b.addExecutable(.{
        .name = "release-check",
        .root_module = release_check_mod,
    });
    const release_check_cmd = b.addRunArtifact(release_check_exe);
    release_check_cmd.has_side_effects = true;
    release_check_cmd.addPassthruArgs();
    const release_check_step = b.step("release-check", "Print this repository's release-readiness passport");
    release_check_step.dependOn(&release_check_cmd.step);

    const release_check_tests = ctx.addTest(.{ .root_module = release_check_mod });
    const run_release_check_tests = ctx.addRunTest(release_check_tests);
    // The repository-version test reads README.md, VERSION, and the package
    // manifests by relative path, so it must run from the repository root
    // whatever directory the invoker used.
    run_release_check_tests.setCwd(b.path("."));
    const release_check_test_step = b.step("test-release-check", "Run release-passport tests");
    release_check_test_step.dependOn(&run_release_check_tests.step);

    // Repository-only AST metric. Its unit tests pin the AST definition and its
    // input floors. It is never installed in user projects.
    const production_branch_metric_tests = ctx.addTest(.{
        .root_module = production_branch_metric_mod,
    });
    const run_production_branch_metric_tests = ctx.addRunTest(production_branch_metric_tests);
    const production_branch_metric = b.addRunArtifact(production_branch_metric_exe);
    production_branch_metric.addArgs(&.{ "--require-package-floor", "--tracked" });
    production_branch_metric.setCwd(b.path("."));
    production_branch_metric.has_side_effects = true;
    b.step("production-branch-metric", "Measure production branch points in tracked Zig sources").dependOn(&production_branch_metric.step);
    const metric_json = b.addRunArtifact(production_branch_metric_exe);
    metric_json.addArgs(&.{ "--require-package-floor", "--tracked", "--json" });
    metric_json.setCwd(b.path("."));
    metric_json.has_side_effects = true;
    b.step("production-branch-metric-json", "Measure production branch points as JSON").dependOn(&metric_json.step);
    const production_branch_metric_test_step = b.step("test-production-branch-metric", "Test and run the production branch metric");
    production_branch_metric_test_step.dependOn(&run_production_branch_metric_tests.step);
    production_branch_metric_test_step.dependOn(&production_branch_metric.step);

    return .{
        .repo_gate_exe = repo_gate_exe,
        .zts_graph_gate_exe = zts_graph_gate_exe,
        .native_gate_test_step = native_gate_test_step,
        .run_release_check_tests = run_release_check_tests,
        .production_branch_metric_test_step = production_branch_metric_test_step,
    };
}
