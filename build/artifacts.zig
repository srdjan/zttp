//! The installed binaries (`zttp-runtime`, `zttp`, `zts`), optional handler
//! precompilation, and the steps that inspect or run those binaries.

const std = @import("std");
const Context = @import("Context.zig");
const repo_gates = @import("repo_gates.zig");

pub const Binaries = struct {
    runtime_exe: *std.Build.Step.Compile,
    cli_exe: *std.Build.Step.Compile,
    zts_exe: *std.Build.Step.Compile,
    runtime_purity_cmd: *std.Build.Step.Run,
};

pub fn add(ctx: Context, gates: repo_gates.Result) Binaries {
    const b = ctx.b;
    const zts_mod = ctx.zts_mod;
    const runtime_dep = ctx.runtime_dep;

    // Internal precompile tool used by build steps and the zts CLI.
    const precompile_exe = b.addExecutable(.{
        .name = "precompile",
        .root_module = b.createModule(.{
            .root_source_file = ctx.tools_dep.path("src/precompile_cli.zig"),
            .target = b.graph.host,
            .optimize = ctx.optimize,
        }),
    });
    precompile_exe.root_module.addImport("zts", ctx.zts_host_mod);
    precompile_exe.root_module.addImport("zttp_proof_checker", ctx.proofCheckerHostMod());
    precompile_exe.root_module.addImport("project_config", ctx.project_config_host_mod);

    // Runtime template binary — used for self-contained outputs and direct
    // runtime tests. Minimal dependencies:
    // only what's needed to serve HTTP and execute a (possibly embedded)
    // handler. No pi_app, no deploy, no zts_cli.
    const runtime_exe = b.addExecutable(.{
        .name = "zttp-runtime",
        .root_module = runtime_dep.module("runtime_main"),
    });

    var embedded_handler: ?std.Build.LazyPath = null;

    // If handler is specified, precompile it and add as dependency
    if (ctx.precompile.handler_path) |path| {
        // Run precompile tool to generate embedded handler
        const run_precompile = b.addRunArtifact(precompile_exe);
        addPrecompileArgs(run_precompile, ctx.precompile);
        run_precompile.addArg(path);
        run_precompile.addFileInput(if (std.fs.path.isAbsolute(path)) b.graph.cwdRelativePath(path) else b.path(path));
        embedded_handler = run_precompile.addOutputFileArg2("embedded_handler.zig", .{});
        // CHECK reads imported files through its revision reader; rerun so
        // transitive edits cannot reuse a stale precompiled artifact.
        run_precompile.has_side_effects = true;

        // Add the generated module (with zts dependency for transpiled handlers)
        runtime_exe.root_module.addAnonymousImport("embedded_handler", .{
            .root_source_file = embedded_handler.?,
            .imports = &.{
                .{ .name = "zts", .module = zts_mod },
            },
        });
    } else {
        // No handler specified - create a stub module
        Context.attachEmbeddedHandlerStub(runtime_exe, runtime_dep, zts_mod);
    }

    b.installArtifact(runtime_exe);

    // Developer CLI — the primary user-facing `zttp` binary. Contains init,
    // dev, serve, check, compile, prove, mock, expert, local deploy,
    // doctor, and the proof/proof-ledger tools. Hosted deploy account verbs
    // are intentionally absent from CLI dispatch in the beta.
    const cli_exe = b.addExecutable(.{
        .name = "zttp",
        .root_module = runtime_dep.module("cli_main"),
    });
    if (embedded_handler) |source| {
        cli_exe.root_module.addAnonymousImport("embedded_handler", .{
            .root_source_file = source,
            .imports = &.{
                .{ .name = "zts", .module = zts_mod },
            },
        });
    } else {
        Context.attachEmbeddedHandlerStub(cli_exe, runtime_dep, zts_mod);
    }
    b.installArtifact(cli_exe);

    // Compiler/analyzer CLI installed for IDE and CI integrations that call
    // the analyzer directly. Pi-free by design: the interactive `expert` and
    // session `ledger` commands live only in the developer `zttp` binary, so
    // the ~37 KLOC agent (and its network/credential surface) is compiled
    // exactly once across the whole build.
    const zts_exe = b.addExecutable(.{
        .name = "zts",
        .root_module = b.createModule(.{
            .root_source_file = b.path("zts_main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
        }),
    });
    zts_exe.root_module.addImport("zts_cli", ctx.zts_cli_mod);
    b.installArtifact(zts_exe);

    // The drift gate must inspect this build's executable, not a possibly
    // stale installation left in zig-out by an earlier invocation.
    gates.meta_drift.addFileArg(zts_exe.getEmittedBin());
    gates.agent_determinism.addFileArg(zts_exe.getEmittedBin());
    const module_specs = std.Build.Step.Run.create(b, "check-module-specs");
    module_specs.addFileArg(zts_exe.getEmittedBin());
    module_specs.addArgs(&.{ "module-spec-render", "--check" });
    module_specs.has_side_effects = true;
    gates.docs_drift_step.dependOn(&module_specs.step);
    const module_spec_probe = b.addSystemCommand(&.{
        "/bin/sh",               "-c",
        \\set -eu
        \\case "$1" in /*) zts=$1 ;; *) zts=$PWD/$1 ;; esac
        \\probe_dir=$(mktemp -d)
        \\trap 'rm -rf "$probe_dir"' EXIT
        \\git ls-files -z -- 'packages/modules/module-specs/*.json' docs/virtual-modules/README.md > "$probe_dir/inputs"
        \\test -s "$probe_dir/inputs"
        \\tar --null -T "$probe_dir/inputs" -cf "$probe_dir/files.tar"
        \\mkdir "$probe_dir/root"
        \\tar -xf "$probe_dir/files.tar" -C "$probe_dir/root"
        \\(cd "$probe_dir/root" && "$zts" module-spec-render --check)
        \\sed 's/zttp:env/zttp:stale/g' "$probe_dir/root/docs/virtual-modules/README.md" > "$probe_dir/changed"
        \\mv "$probe_dir/changed" "$probe_dir/root/docs/virtual-modules/README.md"
        \\if (cd "$probe_dir/root" && "$zts" module-spec-render --check) > "$probe_dir/result" 2>&1; then exit 1; fi
        \\grep -F 'docs/virtual-modules/README.md' "$probe_dir/result" > /dev/null
        \\printf 'module renderer probe: stale catalog refused\n'
        ,
        "module-renderer-probe",
    });
    module_spec_probe.addFileArg(zts_exe.getEmittedBin());
    module_spec_probe.has_side_effects = true;
    gates.docs_drift_step.dependOn(&module_spec_probe.step);

    // Strip debug info from the three installed binaries when -Dstrip is set.
    // scripts/release.sh passes -Dstrip so shipped tarballs stay small; local
    // builds keep symbols by default. Stripping happens at link time, so it is
    // correct for every cross-compiled -Dtarget.
    if (ctx.strip_enabled) {
        runtime_exe.root_module.strip = true;
        cli_exe.root_module.strip = true;
        zts_exe.root_module.strip = true;
    }

    // Runtime purity guard: the deployable `zttp-runtime` template and the
    // pi-free `zts` analyzer must carry no expert-agent / model-provider
    // surface; the developer `zttp` binary is the sole pi host. Enforces the
    // invariant against future regressions. See scripts/check-runtime-purity.sh.
    const runtime_purity_cmd = b.addSystemCommand(&.{ "/bin/bash", "scripts/check-runtime-purity.sh" });
    runtime_purity_cmd.addFileArg(cli_exe.getEmittedBin());
    runtime_purity_cmd.addFileArg(runtime_exe.getEmittedBin());
    runtime_purity_cmd.addFileArg(zts_exe.getEmittedBin());

    const runtime_purity_step = b.step("test-runtime-purity", "Assert the deployed runtime and analyzer carry no agent/provider surface");
    runtime_purity_step.dependOn(&runtime_purity_cmd.step);

    return .{
        .runtime_exe = runtime_exe,
        .cli_exe = cli_exe,
        .zts_exe = zts_exe,
        .runtime_purity_cmd = runtime_purity_cmd,
    };
}

/// Forward each precompilation `-D` option that is set to the precompile tool.
fn addPrecompileArgs(
    run_precompile: *std.Build.Step.Run,
    opts: Context.PrecompileOptions,
) void {
    if (opts.verify_enabled) {
        run_precompile.addArg("--verify");
    }
    if (opts.sql_schema_path) |sql_schema| {
        run_precompile.addArg("--sql-schema");
        run_precompile.addArg(sql_schema);
    }
    if (opts.contract_enabled) {
        run_precompile.addArg("--contract");
    }
    if (opts.policy_path) |policy| {
        run_precompile.addArg("--policy");
        run_precompile.addArg(policy);
    }
}

/// `zig build run` and `zig build cli`: run the runtime or the dev CLI
/// directly, without triggering the full install step (which would also link
/// the dev CLI and bench binaries).
pub fn addRunSteps(ctx: Context, bins: Binaries) void {
    const b = ctx.b;
    const run_cmd = b.addRunArtifact(bins.runtime_exe);
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the server");
    run_step.dependOn(&run_cmd.step);

    // Dev CLI run command for convenience: `zig build cli -- expert`
    const cli_run_cmd = b.addRunArtifact(bins.cli_exe);
    cli_run_cmd.addPassthruArgs();
    const cli_run_step = b.step("cli", "Run the zttp CLI");
    cli_run_step.dependOn(&cli_run_cmd.step);
}
