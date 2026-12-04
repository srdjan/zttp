//! Build wiring for the flow census gate (plan F0).
//!
//! `test-flow-census` runs the gate over the generated probe census, then the
//! gate's own unit tests. The probes and the expected verdicts live in
//! packages/tools/src/flow_census_probes.zig. Any probe that misses its
//! expected verdict fails the step.

const std = @import("std");
const Context = @import("Context.zig");

pub const Result = struct {
    /// The named step. `zig build test` depends on it.
    step: *std.Build.Step,
};

pub fn add(ctx: Context) Result {
    const gate = ctx.addHostGate(.{
        .name = "flow-census-gate",
        .root = ctx.tools_dep.path("src/flow_census_gate.zig"),
        .step_name = "test-flow-census",
        .description = "Check the flow checker's leak verdicts over the generated probe census",
    });
    return .{ .step = gate.step };
}
