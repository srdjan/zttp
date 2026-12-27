//! Ownership of the closure upvalues
//!
//! The engine has no collector. A request arena reclaims request objects, the
//! context allocator owns the rest, and `GC` owns the upvalues that a closure
//! captures outside a request.

const std = @import("std");
const object = @import("object.zig");

/// The options of `GC.init` in the embedding API. No code reads them.
pub const GCConfig = struct {
    nursery_size: usize = 4 * 1024 * 1024,
    tenured_initial_size: usize = 16 * 1024 * 1024,
    advancing_wavefront: bool = true,
    sweep_chunk_size: usize = 4096,
    max_major_gc_threshold: usize = 1 << 22,
    hybrid_mode: bool = false,
};

pub const GC = struct {
    /// Closures can share an upvalue, so no closure can free one alone. The
    /// arena frees all of them at teardown.
    upvalues: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, _: GCConfig) !GC {
        return .{ .upvalues = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *GC) void {
        self.upvalues.deinit();
    }

    pub fn acquireUpvalue(self: *GC) !*object.Upvalue {
        return self.upvalues.allocator().create(object.Upvalue);
    }
};

test "GC frees every acquired upvalue at teardown" {
    var gc_state = try GC.init(std.testing.allocator, .{});
    defer gc_state.deinit();

    const first = try gc_state.acquireUpvalue();
    const second = try gc_state.acquireUpvalue();
    try std.testing.expect(first != second);
}
