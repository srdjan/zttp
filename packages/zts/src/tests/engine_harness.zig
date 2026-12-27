//! Test support: a Context with the GC and the arena that back it.

const std = @import("std");
const context = @import("../context.zig");
const gc_mod = @import("../gc.zig");

pub const Harness = struct {
    arena: std.heap.ArenaAllocator,
    gc: gc_mod.GC,
    ctx: *context.Context,

    fn deinit(self: *Harness) void {
        self.ctx.deinit();
        self.gc.deinit();
        self.arena.deinit();
    }
};

/// The caller releases the result with `releaseHarness`.
pub fn harness() !*Harness {
    const h = try std.testing.allocator.create(Harness);
    errdefer std.testing.allocator.destroy(h);
    h.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer h.arena.deinit();
    const allocator = h.arena.allocator();
    h.gc = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    errdefer h.gc.deinit();
    h.ctx = try context.Context.init(allocator, &h.gc, .{});
    return h;
}

pub fn releaseHarness(h: *Harness) void {
    h.deinit();
    std.testing.allocator.destroy(h);
}
