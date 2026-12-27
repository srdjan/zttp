//! Ownership of the closure upvalues
//!
//! `GC` owns an `UpvaluePool`, which frees every upvalue at teardown. The
//! engine has no collector: a request arena reclaims request objects, and the
//! context allocator owns the rest.

const std = @import("std");
const value = @import("value.zig");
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

/// Pool of pre-allocated Upvalue objects for efficient closure creation
/// Uses a free list for O(1) acquire/release operations
pub const UpvaluePool = struct {
    /// Free list of available upvalues (intrusive linked list via next pointer)
    free_list: ?*object.Upvalue = null,
    /// Number of upvalues currently in the free list
    free_count: u32 = 0,
    /// Total upvalues allocated (for stats)
    total_allocated: u32 = 0,
    /// Number of pool hits (reused from free list)
    pool_hits: u64 = 0,
    /// Allocator for new allocations when pool is empty
    allocator: std.mem.Allocator,
    /// Every live allocation, including checked-out upvalues. Closures can
    /// share an upvalue and therefore cannot destroy it independently. This
    /// registry gives the owning GC a complete teardown path even when an
    /// upvalue never returns to the free list.
    allocated: std.ArrayListUnmanaged(*object.Upvalue) = .empty,
    /// Maximum size of the free list (to bound memory usage)
    max_pool_size: u32 = 256,

    pub fn init(allocator: std.mem.Allocator) UpvaluePool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *UpvaluePool) void {
        for (self.allocated.items) |uv| {
            self.allocator.destroy(uv);
        }
        self.allocated.deinit(self.allocator);
        self.free_list = null;
        self.free_count = 0;
    }

    /// Acquire an upvalue from the pool or allocate a new one
    pub fn acquire(self: *UpvaluePool) !*object.Upvalue {
        if (self.free_list) |uv| {
            @branchHint(.likely);
            // Fast path: reuse from pool
            self.free_list = uv.next;
            self.free_count -= 1;
            self.pool_hits += 1;
            return uv;
        }
        // Slow path: allocate new
        const uv = try self.allocator.create(object.Upvalue);
        errdefer self.allocator.destroy(uv);
        try self.allocated.append(self.allocator, uv);
        self.total_allocated += 1;
        return uv;
    }

    /// Release an upvalue back to the pool for reuse
    pub fn release(self: *UpvaluePool, uv: *object.Upvalue) void {
        if (self.free_count >= self.max_pool_size) {
            // Pool is full, just free it
            var found = false;
            for (self.allocated.items, 0..) |allocated, index| {
                if (allocated != uv) continue;
                _ = self.allocated.swapRemove(index);
                found = true;
                break;
            }
            std.debug.assert(found);
            self.allocator.destroy(uv);
            return;
        }
        // Add to free list
        uv.* = .{
            .location = .{ .closed = value.JSValue.undefined_val },
            .next = self.free_list,
        };
        self.free_list = uv;
        self.free_count += 1;
    }
};

/// Main GC structure
pub const GC = struct {
    /// Upvalue pool for efficient closure creation
    upvalue_pool: UpvaluePool,

    pub fn init(allocator: std.mem.Allocator, _: GCConfig) !GC {
        return .{ .upvalue_pool = UpvaluePool.init(allocator) };
    }

    pub fn deinit(self: *GC) void {
        self.upvalue_pool.deinit();
    }

    /// Acquire an Upvalue from the pool (or allocate new)
    /// Use this instead of allocator.create(Upvalue) for closure creation
    pub fn acquireUpvalue(self: *GC) !*object.Upvalue {
        return self.upvalue_pool.acquire();
    }
};

test "UpvaluePool acquire and release" {
    const allocator = std.testing.allocator;
    var pool = UpvaluePool.init(allocator);
    defer pool.deinit();

    // Initially empty pool
    try std.testing.expectEqual(@as(u32, 0), pool.free_count);
    try std.testing.expectEqual(@as(u64, 0), pool.pool_hits);

    // Acquire first upvalue - should allocate new
    const uv1 = try pool.acquire();
    try std.testing.expectEqual(@as(u32, 1), pool.total_allocated);
    try std.testing.expectEqual(@as(u64, 0), pool.pool_hits);

    // Acquire second upvalue - should allocate new
    const uv2 = try pool.acquire();
    try std.testing.expectEqual(@as(u32, 2), pool.total_allocated);

    // Release first upvalue back to pool
    pool.release(uv1);
    try std.testing.expectEqual(@as(u32, 1), pool.free_count);

    // Acquire again - should reuse from pool (hit)
    const uv3 = try pool.acquire();
    try std.testing.expectEqual(@as(u64, 1), pool.pool_hits);
    try std.testing.expectEqual(@as(u32, 0), pool.free_count);

    // uv3 should be the same as uv1 (reused)
    try std.testing.expectEqual(uv1, uv3);

    // Release both remaining upvalues
    pool.release(uv2);
    pool.release(uv3);
    try std.testing.expectEqual(@as(u32, 2), pool.free_count);
}

test "UpvaluePool owns checked-out allocations through teardown" {
    const allocator = std.testing.allocator;
    var pool = UpvaluePool.init(allocator);
    defer pool.deinit();

    _ = try pool.acquire();
    try std.testing.expectEqual(@as(usize, 1), pool.allocated.items.len);
    try std.testing.expectEqual(@as(u32, 0), pool.free_count);
}

test "UpvaluePool max size limit" {
    const allocator = std.testing.allocator;
    var pool = UpvaluePool.init(allocator);
    pool.max_pool_size = 2; // Set small limit for testing
    defer pool.deinit();

    // Acquire 3 upvalues
    const uv1 = try pool.acquire();
    const uv2 = try pool.acquire();
    const uv3 = try pool.acquire();

    // Release all 3 - only 2 should be pooled, 1 freed
    pool.release(uv1);
    pool.release(uv2);
    pool.release(uv3); // This one exceeds max, should be freed

    try std.testing.expectEqual(@as(u32, 2), pool.free_count);
}
