//! Build wiring for the bytecode identity gate (reset unit 8b).
//!
//! `test-bytecode-identity` compiles every tracked handler and compares the
//! bytecode digests with packages/tools/src/bytecode_identity_golden.txt. The
//! gate reads the handler sources at run time, so its Run step has side effects
//! and reruns on every invocation. The golden text is embedded in the gate
//! binary, so an edit to the golden rebuilds it. The working directory stays
//! the repository root, where the inputs live.

const std = @import("std");
const Context = @import("Context.zig");

pub const Result = struct {
    /// The named step. `zig build test` depends on it.
    step: *std.Build.Step,
};

pub fn add(ctx: Context) Result {
    const gate = ctx.addHostGate(.{
        .name = "bytecode-identity-gate",
        .root = ctx.tools_dep.path("src/bytecode_identity_golden.zig"),
        .step_name = "test-bytecode-identity",
        .description = "Check that emitted handler bytecode matches the committed identity golden",
        .with_tests = false,
    });
    return .{ .step = gate.step };
}
