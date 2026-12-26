const h = @import("helpers.zig");
const value = h.value;
const context = h.context;
const compat = h.compat;
const trace_mod = @import("../trace.zig");

const allocFloat = h.allocFloat;

/// Date.now() - Returns milliseconds since Unix epoch
/// When trace recording is active, the result is recorded as an I/O call
/// so replay can reproduce the exact timestamp.
/// When replay is active, the recorded timestamp is returned instead.
pub fn dateNow(ctx: *context.Context, this: value.JSValue, args: []const value.JSValue) value.JSValue {
    _ = this;
    _ = args;

    // Replay mode: return recorded timestamp
    if (ctx.getModuleState(trace_mod.ReplayState, trace_mod.REPLAY_STATE_SLOT)) |state| {
        const entry = state.nextIO("builtin", "Date.now") orelse return value.JSValue.undefined_val;
        return trace_mod.jsonToJSValue(ctx, entry.result_json);
    }

    const ms = compat.realtimeNowMs() catch {
        return value.JSValue.undefined_val;
    };
    // Return as float since timestamps exceed i32 range
    const result = allocFloat(ctx, @floatFromInt(ms));

    // Record to trace if active (Date.now is a non-determinism source)
    if (ctx.getModuleState(trace_mod.TraceRecorder, trace_mod.TRACE_STATE_SLOT)) |recorder| {
        recorder.recordIO("builtin", "Date.now", ctx, &.{}, result);
    }

    return result;
}
