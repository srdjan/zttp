//! Build wiring for the restriction gate.
//!
//! `test-ts-restrictions` runs the gate over `docs/ts-restrictions.md`, then
//! the gate's own unit tests. The probe inputs live in
//! packages/tools/src/ts_restrictions_probes.zig. The expected codes come only
//! from the document, which reaches the gate through build options.

const std = @import("std");
const Context = @import("Context.zig");

pub const Result = struct {
    /// The named step. `zig build test` depends on it.
    step: *std.Build.Step,
};

pub fn add(ctx: Context) Result {
    const b = ctx.b;
    const doc = b.addOptions();
    doc.addOption([]const u8, "contents", @embedFile("../docs/ts-restrictions.md"));
    const allow = b.addOptions();
    allow.addOption([]const u8, "contents", @embedFile("../scripts/ts-restrictions-unprobed.allow"));

    const gate = ctx.addHostGate(.{
        .name = "ts-restrictions-gate",
        .root = ctx.tools_dep.path("src/ts_restrictions_gate.zig"),
        .step_name = "test-ts-restrictions",
        .description = "Check the compiler against docs/ts-restrictions.md",
    });
    gate.mod.addOptions("ts_restrictions_doc", doc);
    gate.mod.addOptions("ts_restrictions_allow", allow);

    return .{ .step = gate.step };
}
