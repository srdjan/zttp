//! Checks that run the built `zts` and `zttp` binaries against committed
//! fixtures: module governance, the public contract goldens, the
//! generic-intersection matrices, and the direct-tool expert contract.
//!
//! scripts/update-contract-goldens.sh and scripts/update-expert-goldens.sh
//! mirror the addExpertGolden entries here; change both together.

const std = @import("std");
const Context = @import("Context.zig");
const artifacts = @import("artifacts.zig");

pub const Result = struct {
    run_module_governance: *std.Build.Step.Run,
    contract_golden_step: *std.Build.Step,
    generic_intersection_cli_step: *std.Build.Step,
    expert_golden_step: *std.Build.Step,
};

pub fn add(ctx: Context, bins: artifacts.Binaries) Result {
    const b = ctx.b;
    const zts_exe = bins.zts_exe;
    const cli_exe = bins.cli_exe;

    const run_module_governance = runEmitted(b, zts_exe);
    run_module_governance.addArgs(&.{ "verify-modules", "--builtins", "--strict", "--json" });
    const module_governance_step = b.step("test-module-governance", "Run built-in module governance audit");
    module_governance_step.dependOn(&run_module_governance.step);

    // Golden-output checks that run the built `zts` binary and assert
    // stdout is byte-identical to a fixture. Covers the direct-command v1 JSON
    // contract for `meta`, `verify-paths`, and `describe-rule`.
    // Regenerate the fixtures with `scripts/update-expert-goldens.sh` (or by
    // rerunning each command and redirecting into
    // packages/tools/tests/fixtures/expert/) after a deliberate contract
    // change; see docs/zts-expert-contract.md.
    // Public-contract goldens. These pin the analyzer's observable output for a
    // ordinary TypeScript handlers and retained virtual modules, plus three
    // enumeration commands.
    // Their purpose is refactor safety: a change that claims to preserve
    // behavior must leave every byte here untouched. Contract JSON carries no
    // timestamps, absolute paths, or version strings, so it is byte-stable by
    // construction (verified by rerunning each command before committing).
    // Regenerate with `scripts/update-contract-goldens.sh` after a DELIBERATE
    // contract change, and review the diff: a golden that moves without an
    // intended reason is the gate doing its job.
    const contract_golden_step = b.step("test-contract-golden", "Check analyzer contract output against golden fixtures");
    const contract_fixtures = "packages/tools/tests/fixtures/contract";
    // Exit codes are part of the contract: plain_ts exits 0 and modules_all
    // carries diagnostics and exits 1.
    addExpertGolden(b, contract_golden_step, zts_exe, &.{
        "check", contract_fixtures ++ "/plain_ts.ts", "--json", "--contract",
    }, contract_fixtures ++ "/plain_ts.contract.golden.json", 0);
    addExpertGolden(b, contract_golden_step, zts_exe, &.{
        "check", contract_fixtures ++ "/modules_all.ts", "--json", "--contract",
    }, contract_fixtures ++ "/modules_all.contract.golden.json", 1);
    addExpertGolden(b, contract_golden_step, zts_exe, &.{ "features", "--json" }, contract_fixtures ++ "/features.golden.json", 0);
    addExpertGolden(b, contract_golden_step, zts_exe, &.{ "modules", "--json" }, contract_fixtures ++ "/modules.golden.json", 0);
    addExpertGolden(b, contract_golden_step, zts_exe, &.{ "restrictions", "--json" }, contract_fixtures ++ "/restrictions.golden.json", 0);

    // Instantiating a generic application must preserve every intersection
    // obligation, including members beyond sixteen. Run the real analyzer so
    // the gate protects the public verdict, not only the representation.
    const generic_intersection_cli_step = b.step(
        "test-generic-intersection-cli-matrix",
        "Run wide generic-intersection reject and safe-contrast fixtures",
    );
    const generic_intersection_fixtures = "packages/tools/tests/fixtures/generic-intersection";
    addExpertExitCheck(b, generic_intersection_cli_step, zts_exe, &.{
        "check", generic_intersection_fixtures ++ "/accept_all_17.ts", "--json",
    }, 0);
    addExpertGolden(b, generic_intersection_cli_step, zts_exe, &.{
        "check", generic_intersection_fixtures ++ "/reject_member_17.ts", "--json",
    }, generic_intersection_fixtures ++ "/reject_member_17.golden.json", 1);

    const expert_golden_step = b.step("test-expert-golden", "Check zts direct tool contract against golden fixtures");
    const fixtures_root = "packages/tools/tests/fixtures/expert";
    // `meta --json` leads with `compiler_version`, which bumps every release.
    // Pinning it in a byte-exact golden made the fixture stale on each release
    // for no contract value. Assert the version-independent tail exactly (policy
    // hash, module hash, rule count, categories, mode) and only that the
    // version field is present, so the meaningful contract stays covered.
    addExpertMetaGolden(b, expert_golden_step, zts_exe, fixtures_root ++ "/meta.golden.json");
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "verify-paths",
        fixtures_root ++ "/clean_handler.ts",
        "--json",
    }, fixtures_root ++ "/verify_paths_clean.golden.json", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "verify-paths",
        fixtures_root ++ "/missing.ts",
        "--json",
    }, fixtures_root ++ "/verify_paths_missing.golden.json", 1);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{ "search", "guard", "--json" }, fixtures_root ++ "/search_guard.golden.json", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{ "describe-rule", "ZTS303", "--json" }, fixtures_root ++ "/describe_rule_ZTS303.golden.json", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "canonicalize",
        fixtures_root ++ "/canonicalize_mixed.ts",
        "--json",
    }, fixtures_root ++ "/canonicalize_mixed.golden.json", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "canonicalize",
        fixtures_root ++ "/canonicalize_mixed.ts",
        "--json",
        "--simulate",
    }, fixtures_root ++ "/canonicalize_mixed_simulate.golden.json", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "verify-paths",
        fixtures_root ++ "/clean_handler.ts",
    }, fixtures_root ++ "/verify_paths_clean_text.golden.txt", 0);
    addExpertGolden(b, expert_golden_step, zts_exe, &.{
        "verify-paths",
        fixtures_root ++ "/missing.ts",
    }, fixtures_root ++ "/verify_paths_missing_text.golden.txt", 1);

    // Exit-code contract for help/error paths. Stdout isn't pinned because
    // help text edits should not break tests; only the exit code is part of
    // the contract. The `expert` command now lives only in the developer
    // `zttp` binary (cli_exe); analyzer commands stay on `zts` (zts_exe).
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "expert", "--help" }, 0);

    // `init --expert` performs the same readiness check before scaffolding.
    // The follow-up absence check is the execution floor for that ordering.
    const init_preflight_root = b.addWriteFiles();
    _ = init_preflight_root.add("preflight-fixture", "");
    const init_preflight = runEmitted(b, cli_exe);
    init_preflight.addArgs(&.{ "init", "demo", "--expert" });
    init_preflight.setCwd(init_preflight_root.getDirectory());
    init_preflight.removeEnvironmentVariable("HOME");
    init_preflight.removeEnvironmentVariable("DEEPSEEK_API_KEY");
    init_preflight.setEnvironmentVariable("ZTTP_MLX_BASE_URL", "http://127.0.0.1:1");
    init_preflight.expectExitCode(1);
    // Names the default provider's credential, so moving the default without
    // moving this line fails here rather than shipping a message for a provider
    // the preflight does not check.
    init_preflight.expectStdErrMatch("--provider deepseek requires DEEPSEEK_API_KEY");
    const init_preflight_absence = b.addSystemCommand(&.{ "/bin/test", "!", "-e", "demo" });
    init_preflight_absence.setCwd(init_preflight_root.getDirectory());
    init_preflight_absence.step.dependOn(&init_preflight.step);
    expert_golden_step.dependOn(&init_preflight_absence.step);
    addExpertExitCheck(b, expert_golden_step, zts_exe, &.{ "meta", "--help" }, 0);
    addExpertExitCheck(b, expert_golden_step, zts_exe, &.{ "verify-paths", "--help" }, 0);
    addExpertExitCheck(b, expert_golden_step, zts_exe, &.{ "verify-paths", fixtures_root ++ "/clean_handler.ts", "--help" }, 0);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "expert", "no-such-sub" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "ledger", "--help" }, 0);
    addExpertExitCheck(b, expert_golden_step, zts_exe, &.{"verify-paths"}, 1);

    // A script reads the version from stdout, so both binaries print it there
    // and nothing on stderr.
    addVersionCheck(b, expert_golden_step, zts_exe, "zts ");
    addVersionCheck(b, expert_golden_step, cli_exe, "zttp ");

    // A usage error prints one line that names the command and its help, and
    // no Zig error trace.
    addUsageErrorCheck(b, expert_golden_step, cli_exe, &.{ "ledger", "nosuch" }, "zttp ledger: invalid arguments (UnknownArgument). Run `zttp ledger --help` for usage.\n");
    addUsageErrorCheck(b, expert_golden_step, cli_exe, &.{ "ledger", "stats", "--bogus" }, "zttp ledger: invalid arguments (InvalidArgument). Run `zttp ledger --help` for usage.\n");
    addUsageErrorCheck(b, expert_golden_step, cli_exe, &.{ "expert", "--yes", "--no-edit" }, "error: --yes and --no-edit are mutually exclusive\n");

    // Machine-command unknown-flag contract (plan 009): a typo'd flag is a loud
    // non-zero exit via the clean dev-CLI mapping, not a silently-ignored arg
    // that yields wrong output for tool/CI callers; valid invocations stay
    // exit 0. These run the developer `zttp` binary (cli_exe), which owns the
    // invalid-arguments message; the analyzer `zts` binary shares the same
    // dispatch. Stdout is intentionally not pinned.
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "features", "--josn" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "features", "--json" }, 0);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "modules", "--josn" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "modules", "--json" }, 0);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "meta", "--josn" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "meta", "--json" }, 0);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "describe-rule", "--josn" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "describe-rule", "ZTS303" }, 0);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "search", "--josn" }, 1);
    addExpertExitCheck(b, expert_golden_step, cli_exe, &.{ "search", "guard" }, 0);

    return .{
        .run_module_governance = run_module_governance,
        .contract_golden_step = contract_golden_step,
        .generic_intersection_cli_step = generic_intersection_cli_step,
        .expert_golden_step = expert_golden_step,
    };
}

fn addExpertGolden(
    b: *std.Build,
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    args: []const []const u8,
    golden_rel: []const u8,
    expected_exit: u8,
) void {
    addExpertRun(b, step, exe, args, expected_exit, golden_rel);
}

/// Version-agnostic golden for `meta --json`. The command's first field is
/// `compiler_version`, which changes every release; matching the whole line
/// byte-for-byte pinned it and made the fixture stale on each version bump.
/// Instead assert the version-independent tail (from `,"policy_version"` to the
/// end) byte-exactly, plus that a `compiler_version` field is present. The
/// golden's stored version value is therefore illustrative, not compared.
fn addExpertMetaGolden(
    b: *std.Build,
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    golden_rel: []const u8,
) void {
    b.dependOnFileContents(b.path(golden_rel));
    const golden_path = b.root.joinString(b.allocator, golden_rel) catch @panic("OOM");
    const golden = std.Io.Dir.cwd().readFileAlloc(b.graph.io, golden_path, b.allocator, .unlimited) catch |err| {
        std.debug.panic("missing expert golden fixture {s}: {s}", .{ golden_rel, @errorName(err) });
    };
    const marker = ",\"policy_version\":";
    const idx = std.mem.find(u8, golden, marker) orelse
        std.debug.panic("meta golden {s} is missing the {s} field", .{ golden_rel, marker });
    const version_independent_tail = golden[idx..];

    const run = runEmitted(b, exe);
    run.addArgs(&.{ "meta", "--json" });
    run.expectExitCode(0);
    run.expectStdOutMatch("{\"compiler_version\":\"");
    run.expectStdOutMatch(version_independent_tail);
    step.dependOn(&run.step);
}

fn addVersionCheck(b: *std.Build, step: *std.Build.Step, exe: *std.Build.Step.Compile, prefix: []const u8) void {
    const run = runEmitted(b, exe);
    run.addArg("--version");
    run.expectExitCode(0);
    run.expectStdOutEqual(b.fmt("{s}{s}\n", .{ prefix, @import("../build.zig.zon").version }));
    run.expectStdErrEqual("");
    step.dependOn(&run.step);
}

fn addUsageErrorCheck(b: *std.Build, step: *std.Build.Step, exe: *std.Build.Step.Compile, args: []const []const u8, stderr: []const u8) void {
    const run = runEmitted(b, exe);
    run.addArgs(args);
    run.expectExitCode(1);
    run.expectStdOutEqual("");
    run.expectStdErrEqual(stderr);
    step.dependOn(&run.step);
}

/// Only the exit code is asserted: help/error text is not part of the
/// contract, so editorial changes don't break the build.
fn addExpertExitCheck(
    b: *std.Build,
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    args: []const []const u8,
    expected_exit: u8,
) void {
    addExpertRun(b, step, exe, args, expected_exit, null);
}

/// When `golden_rel` is null, only the exit code is asserted.
fn addExpertRun(
    b: *std.Build,
    step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
    args: []const []const u8,
    expected_exit: u8,
    golden_rel: ?[]const u8,
) void {
    const run = runEmitted(b, exe);
    run.addArgs(args);
    // A handler argument is a plain string in argv, so the run step does not
    // see it as an input and reuses a cached result after the handler is
    // edited: measured by breaking a fixture and watching the step still pass.
    // Declare each one as a file input so the edit reruns the command. A
    // golden that tests the missing-file path passes a handler that does not
    // exist on purpose; there is nothing to track for it.
    for (args) |arg| {
        if (!std.mem.endsWith(u8, arg, ".ts") and !std.mem.endsWith(u8, arg, ".tsx")) continue;
        if (std.fs.path.isAbsolute(arg)) continue;
        b.dependOnDirectoryContents(b.path(std.fs.path.dirname(arg) orelse "."));
        b.root.access(b.graph.io, arg, .{}) catch continue;
        run.addFileInput(b.path(arg));
    }
    run.expectExitCode(expected_exit);
    // Zig 0.16's run-step still fails non-zero commands that write to stderr
    // unless a stderr check exists. Matching the empty string keeps the
    // contract at "only the exit code matters" for exit-only checks.
    if (golden_rel == null and expected_exit != 0) {
        run.expectStdErrMatch("");
    }
    if (golden_rel) |rel| {
        run.addCheck(.{ .expect_stdout_snapshot = b.path(rel) });
    }
    step.dependOn(&run.step);
}

/// Zig 0.17 runs an installed artifact from its `zig-out` copy, which a
/// concurrent install can replace mid-run. Run the build's own output instead.
fn runEmitted(b: *std.Build, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{exe.name}));
    run.addFileArg(exe.getEmittedBin());
    return run;
}
