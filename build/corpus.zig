//! The golden diagnostic corpus gate (tests/corpus) and its golden writer.
//!
//! `test-diagnostic-corpus` runs the gate over every case, then the gate's own
//! unit tests. `diagnostic-corpus-write` rewrites the goldens and is a human
//! action, a manual route in agents.json. Arguments after `--` filter
//! both by path substring; a filter that matches no case fails the gate.
//!
//! The gate also reads `instruction_counter.zig` (same module root, so no
//! import wiring is needed) and fails a case above its instruction budget;
//! `-- --report-costs` lists every case's cost, `-- --cpu-time` forces the
//! report-only fallback source. Both are gate flags, not filters.

const std = @import("std");
const Context = @import("Context.zig");

pub const Result = struct {
    /// The named step. `zig build test` depends on it.
    step: *std.Build.Step,
};

pub fn add(ctx: Context) Result {
    const b = ctx.b;
    const gate = ctx.addHostGate(.{
        .name = "diagnostic-corpus-gate",
        .root = ctx.tools_dep.path("src/diagnostic_corpus_gate.zig"),
        .step_name = "test-diagnostic-corpus",
        .description = "Check every tests/corpus case against its golden diagnostics",
    });

    const write = b.addRunArtifact(gate.exe);
    write.addArg("--write");
    write.addPassthruArgs();
    write.has_side_effects = true;
    const write_step = b.step("diagnostic-corpus-write", "Rewrite the tests/corpus goldens from the current check output");
    write_step.dependOn(&write.step);

    return .{ .step = gate.step };
}
