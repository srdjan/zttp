//! Per-request trace recording: lazily creates the request's TraceRecorder,
//! records the request, and on completion records timing meta + flushes.
//! `RequestTrace` is the trace state of one HandlerInstance.
//!
//! Usage in the hot path:
//!     const timer = setupRequestRecorder(&trace, ctx, allocator, request);
//!     defer finishRequestRecorder(&trace, ctx, trace_file_path, timer);
//! plus `recordResponse(&trace, &response)` at each response site.

const std = @import("std");
const zq = @import("zts");
const compat = @import("zts").compat;
const openTraceFile = @import("runtime_config.zig").openTraceFile;
const http_types = @import("http_types.zig");

const HttpResponse = @import("http_types.zig").HttpResponse;
const HttpRequestView = http_types.HttpRequestView;
const splitHeaderKV = @import("runtime_http.zig").splitHeaderKV;

/// The trace file and its mutex belong to whoever opened them: an instance that
/// calls `openFile` also calls `closeFile`, and a pooled instance borrows the
/// pool's pair. The recorder always belongs to the instance.
pub const RequestTrace = struct {
    trace_file: ?std.c.fd_t = null,
    trace_mutex: ?*zq.trace.TraceMutex = null,
    trace_recorder: ?*zq.TraceRecorder = null,

    /// A failure can leave the file open, so the caller still runs `closeFile`.
    pub fn openFile(self: *RequestTrace, allocator: std.mem.Allocator, path: []const u8) !void {
        self.trace_file = openTraceFile(allocator, path) catch |err| {
            std.log.err("Failed to open trace file '{s}': {}", .{ path, err });
            return err;
        };
        const mutex = try allocator.create(zq.trace.TraceMutex);
        mutex.* = .{};
        self.trace_mutex = mutex;
    }

    pub fn closeFile(self: *RequestTrace, allocator: std.mem.Allocator) void {
        if (self.trace_file) |fd| std.Io.Threaded.closeFd(fd);
        if (self.trace_mutex) |m| allocator.destroy(m);
    }

    /// `allocator` is the one that `setupRequestRecorder` received.
    pub fn destroyRecorder(self: *RequestTrace, allocator: std.mem.Allocator) void {
        const rec = self.trace_recorder orelse return;
        rec.deinit();
        allocator.destroy(rec);
        self.trace_recorder = null;
    }
};

/// No-op destructor for TRACE_STATE_SLOT: `RequestTrace` is the sole owner of
/// `trace_recorder` and frees it in `destroyRecorder`, preventing double-free
/// or UAF if a handler panics before `finishRequestRecorder` runs.
fn noopTraceDestructor(_: *anyopaque, _: std.mem.Allocator) void {}

/// Set up the per-request recorder (lazily creating it on first request) and
/// record the inbound request. Returns the timer to hand to
/// `finishRequestRecorder`, or null when tracing is not configured.
pub fn setupRequestRecorder(
    trace: *RequestTrace,
    ctx: *zq.Context,
    allocator: std.mem.Allocator,
    request: HttpRequestView,
) ?compat.Timer {
    var trace_timer: ?compat.Timer = null;
    if (trace.trace_file != null and trace.trace_mutex != null) {
        if (trace.trace_recorder == null) {
            trace.trace_recorder = allocator.create(zq.TraceRecorder) catch null;
            if (trace.trace_recorder) |rec| {
                rec.* = zq.TraceRecorder.init(
                    allocator,
                    trace.trace_file.?,
                    trace.trace_mutex.?,
                );
            }
        }
        if (trace.trace_recorder) |rec| {
            rec.reset();
            ctx.setModuleState(
                zq.TRACE_STATE_SLOT,
                @ptrCast(rec),
                &noopTraceDestructor,
            );

            var h_names: [64][]const u8 = undefined;
            var h_values: [64][]const u8 = undefined;
            const hcount = splitHeaderKV(request.headers.items, &h_names, &h_values);
            rec.recordRequestRaw(
                request.method,
                request.url,
                h_names[0..hcount],
                h_values[0..hcount],
                request.body,
            );
            trace_timer = compat.Timer.start() catch null;
        }
    }
    return trace_timer;
}

/// Record timing meta and flush after the handler completes, then detach the
/// recorder from module_state so the next request starts fresh.
pub fn finishRequestRecorder(
    trace: *RequestTrace,
    ctx: *zq.Context,
    trace_file_path: ?[]const u8,
    trace_timer: ?compat.Timer,
) void {
    if (trace.trace_recorder) |rec| {
        var timer = trace_timer;
        const duration_us: u64 = if (timer) |*t| t.read() / 1000 else 0;
        rec.recordMeta(duration_us, trace_file_path orelse "unknown", 0);
        rec.flush();
        ctx.module_state[zq.TRACE_STATE_SLOT] = null;
    }
}

/// Record a response into the active recorder (no-op when tracing is inactive).
pub fn recordResponse(trace: *RequestTrace, response: *const HttpResponse) void {
    const rec = trace.trace_recorder orelse return;
    if (!rec.active) return;

    var h_names: [64][]const u8 = undefined;
    var h_values: [64][]const u8 = undefined;
    const hcount = splitHeaderKV(response.headers.items, &h_names, &h_values);
    rec.recordResponse(
        response.status,
        h_names[0..hcount],
        h_values[0..hcount],
        response.body,
    );
}
