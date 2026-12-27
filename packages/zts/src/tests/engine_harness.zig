//! Test support: a Context with the arena that backs it.

const std = @import("std");
const context = @import("../context.zig");

pub const Harness = struct {
    arena: std.heap.ArenaAllocator,
    ctx: *context.Context,

    fn deinit(self: *Harness) void {
        self.ctx.deinit();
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
    h.ctx = try context.Context.init(allocator, .{});
    return h;
}

pub fn releaseHarness(h: *Harness) void {
    h.deinit();
    std.testing.allocator.destroy(h);
}
