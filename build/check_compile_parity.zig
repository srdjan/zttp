//! Compare the observable results of the public check, compile, build, and deploy commands.

const std = @import("std");
const Context = @import("Context.zig");
const artifacts = @import("artifacts.zig");

pub fn add(ctx: Context, bins: artifacts.Binaries) *std.Build.Step {
    const b = ctx.b;
    const mod = b.createModule(.{
        .root_source_file = ctx.tools_dep.path("src/check_compile_parity.zig"),
        .target = b.graph.host,
        .optimize = ctx.optimize,
        .link_libc = true,
    });
    mod.addImport("zts", ctx.zts_host_mod);
    mod.addAnonymousImport("self_extract", .{
        .root_source_file = ctx.runtime_dep.path("src/self_extract.zig"),
        .imports = &.{.{ .name = "zts", .module = ctx.zts_host_mod }},
    });
    const exe = b.addExecutable(.{ .name = "check-compile-parity", .root_module = mod });
    const run = b.addRunArtifact(exe);
    run.addArtifactArg2(withoutErrorTracing(b, bins.zts_exe), .{ .make_absolute = true });
    run.addArtifactArg2(withoutErrorTracing(b, bins.cli_exe), .{ .make_absolute = true });
    run.addArtifactArg2(bins.runtime_exe, .{ .make_absolute = true });
    run.addPassthruArgs();
    run.setCwd(b.path("."));
    run.has_side_effects = true;

    const step = b.step("test-check-compile-parity", "Check public check, compile, build, and deploy results against the parity golden");
    step.dependOn(&run.step);
    step.dependOn(&ctx.addRunTest(ctx.addTest(.{ .root_module = mod })).step);
    return step;
}

fn withoutErrorTracing(b: *std.Build, bin: *std.Build.Step.Compile) *std.Build.Step.Compile {
    // Zig error return traces include checkout paths and source line numbers.
    // Keep them off in the parity executables so their stderr is repeatable.
    const root = b.allocator.create(std.Build.Module) catch @panic("OOM");
    root.init(b, .{ .existing = bin.root_module });
    root.error_tracing = false;
    return b.addExecutable(.{ .name = bin.name, .root_module = root });
}
