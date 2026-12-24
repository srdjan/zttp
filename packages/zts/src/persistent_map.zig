//! An immutable map with structural sharing: a binary Patricia trie over an
//! integer key. A copy of a map is a copy of its root, and a write builds only
//! the path to one key. A join of two maps that share a subtree visits that
//! subtree once and keeps the result on it, so the cost of a later join follows
//! the difference and not the size.
//!
//! The shape depends only on the set of keys, never on insertion order, and an
//! iterator yields the entries in ascending key order. Every node is an arena
//! allocation, so there is no `deinit`.

const std = @import("std");

/// `Rules` holds:
///
/// - `bits(K) Bits`: an injective map from a key to an unsigned integer.
/// - `join(arena, V, V) Error!V`: the join of two values under one key.
/// - `eql(V, V) bool`: semantic equality. `eql(v, v)` is true for every `v`.
/// - `same(V, V) bool`: representation equality. It may answer false for two
///   equal values, and it never answers true for two values that differ.
///
/// `join(v, v)` need not be `v`, so a shared subtree still joins with itself.
/// It must be a fixed point: for `w = join(v, v)`, each of `join(v, w)`,
/// `join(w, v)`, and `join(w, w)` gives `w` again.
pub fn PersistentMap(comptime K: type, comptime V: type, comptime Rules: type) type {
    return struct {
        const Self = @This();
        const Bits = @typeInfo(@TypeOf(Rules.bits)).@"fn".return_type.?;
        const bit_count = @bitSizeOf(Bits);
        const Shift = std.math.Log2Int(Bits);

        const Leaf = struct {
            bits: Bits,
            /// The join of this leaf with itself, once a join asked for it.
            doubled: ?Ref = null,
            key: K,
            value: V,
        };

        /// Every key below a branch agrees on the bits above `bit`. The keys of
        /// `zero` hold 0 in `bit`, and the keys of `one` hold 1.
        const Branch = struct {
            /// A key of this subtree with `bit` and the bits below it cleared.
            prefix: Bits,
            bit: Shift,
            /// The join of this subtree with itself, once a join asked for it.
            doubled: ?Ref = null,
            zero: Ref,
            one: Ref,

            fn child(self: *const Branch, bits: Bits) Ref {
                return if (bits >> self.bit & 1 == 0) self.zero else self.one;
            }
        };

        const Ref = union(enum) {
            leaf: *Leaf,
            branch: *Branch,

            fn eql(a: Ref, b: Ref) bool {
                return switch (a) {
                    .leaf => |leaf| b == .leaf and b.leaf == leaf,
                    .branch => |branch| b == .branch and b.branch == branch,
                };
            }

            fn doubled(self: Ref) *?Ref {
                return switch (self) {
                    .leaf => |leaf| &leaf.doubled,
                    .branch => |branch| &branch.doubled,
                };
            }

            /// Bits that every key of the subtree shares, down to `span`.
            fn sample(self: Ref) Bits {
                return switch (self) {
                    .leaf => |leaf| leaf.bits,
                    .branch => |branch| branch.prefix,
                };
            }

            /// The number of low bits in which keys of the subtree may differ.
            fn span(self: Ref) usize {
                return switch (self) {
                    .leaf => 0,
                    .branch => |branch| @as(usize, branch.bit) + 1,
                };
            }
        };

        root: ?Ref = null,

        pub const empty: Self = .{};

        pub const Entry = struct { key_ptr: *const K, value_ptr: *const V };

        pub fn getPtr(self: Self, key: K) ?*const V {
            const bits = Rules.bits(key);
            var at = self.root orelse return null;
            while (true) switch (at) {
                .leaf => |leaf| return if (leaf.bits == bits) &leaf.value else null,
                .branch => |branch| at = branch.child(bits),
            };
        }

        pub fn get(self: Self, key: K) ?V {
            return (self.getPtr(key) orelse return null).*;
        }

        pub fn contains(self: Self, key: K) bool {
            return self.getPtr(key) != null;
        }

        /// Whether both maps are one stored map. Two maps with equal entries
        /// may answer false.
        pub fn same(a: Self, b: Self) bool {
            const left = a.root orelse return b.root == null;
            return left.eql(b.root orelse return false);
        }

        /// Bind `key` to `value`, in place of an earlier value. A write of the
        /// value that the map already holds keeps the map, so it stays shared.
        pub fn put(self: *Self, arena: std.mem.Allocator, key: K, value: V) std.mem.Allocator.Error!void {
            if (self.getPtr(key)) |held| if (Rules.same(held.*, value)) return;
            const leaf = try newLeaf(arena, Rules.bits(key), key, value);
            self.root = if (self.root) |root| try insert(arena, root, leaf) else leaf;
        }

        fn newLeaf(arena: std.mem.Allocator, bits: Bits, key: K, value: V) std.mem.Allocator.Error!Ref {
            const leaf = try arena.create(Leaf);
            leaf.* = .{ .bits = bits, .key = key, .value = value };
            return .{ .leaf = leaf };
        }

        fn newBranch(arena: std.mem.Allocator, prefix: Bits, bit: Shift, zero: Ref, one: Ref) std.mem.Allocator.Error!Ref {
            const branch = try arena.create(Branch);
            branch.* = .{ .prefix = prefix, .bit = bit, .zero = zero, .one = one };
            return .{ .branch = branch };
        }

        fn withChild(arena: std.mem.Allocator, branch: *const Branch, bits: Bits, next: Ref) std.mem.Allocator.Error!Ref {
            const low = bits >> branch.bit & 1 == 0;
            return newBranch(arena, branch.prefix, branch.bit, if (low) next else branch.zero, if (low) branch.one else next);
        }

        /// The highest bit above both spans in which the subtrees differ, or
        /// null when one subtree belongs inside the other.
        fn divergence(a: Ref, b: Ref) ?Shift {
            const difference = a.sample() ^ b.sample();
            if (difference == 0) return null;
            const top = bit_count - 1 - @as(usize, @clz(difference));
            return if (top >= @max(a.span(), b.span())) @intCast(top) else null;
        }

        fn fork(arena: std.mem.Allocator, bit: Shift, a: Ref, b: Ref) std.mem.Allocator.Error!Ref {
            const above = ~@as(Bits, 0) << bit;
            const prefix = a.sample() & (above ^ (@as(Bits, 1) << bit));
            const a_low = a.sample() >> bit & 1 == 0;
            return newBranch(arena, prefix, bit, if (a_low) a else b, if (a_low) b else a);
        }

        fn insert(arena: std.mem.Allocator, at: Ref, leaf: Ref) std.mem.Allocator.Error!Ref {
            if (divergence(at, leaf)) |bit| return fork(arena, bit, at, leaf);
            return switch (at) {
                .leaf => leaf,
                .branch => |branch| withChild(arena, branch, leaf.leaf.bits, try insert(arena, branch.child(leaf.leaf.bits), leaf)),
            };
        }

        /// The union of two maps. A key in both holds `join(a, b)`, and a key
        /// in one keeps its value.
        pub fn joinWith(arena: std.mem.Allocator, a: Self, b: Self) std.mem.Allocator.Error!Self {
            const left = a.root orelse return b;
            const right = b.root orelse return a;
            return .{ .root = try joinRef(arena, left, right) };
        }

        fn joinRef(arena: std.mem.Allocator, a: Ref, b: Ref) std.mem.Allocator.Error!Ref {
            if (a.doubled().*) |known| {
                if (a.eql(b) or b.eql(known)) return known;
            }
            if (b.doubled().*) |known| {
                if (a.eql(known)) return known;
            }
            if (!a.eql(b)) return joinNodes(arena, a, b);
            const result = try joinNodes(arena, a, a);
            a.doubled().* = result;
            result.doubled().* = result;
            return result;
        }

        fn joinNodes(arena: std.mem.Allocator, a: Ref, b: Ref) std.mem.Allocator.Error!Ref {
            if (divergence(a, b)) |bit| return fork(arena, bit, a, b);
            if (a.span() > b.span()) {
                const branch = a.branch;
                const before = branch.child(b.sample());
                const after = try joinRef(arena, before, b);
                return if (after.eql(before)) a else withChild(arena, branch, b.sample(), after);
            }
            if (b.span() > a.span()) {
                const branch = b.branch;
                const before = branch.child(a.sample());
                const after = try joinRef(arena, a, before);
                return if (after.eql(before)) b else withChild(arena, branch, a.sample(), after);
            }
            switch (a) {
                .leaf => |left| {
                    const right = b.leaf;
                    const value = try Rules.join(arena, left.value, right.value);
                    if (Rules.same(value, left.value)) return a;
                    if (Rules.same(value, right.value)) return b;
                    return newLeaf(arena, left.bits, left.key, value);
                },
                .branch => |left| {
                    const right = b.branch;
                    const zero = try joinRef(arena, left.zero, right.zero);
                    const one = try joinRef(arena, left.one, right.one);
                    if (zero.eql(left.zero) and one.eql(left.one)) return a;
                    if (zero.eql(right.zero) and one.eql(right.one)) return b;
                    return newBranch(arena, left.prefix, left.bit, zero, one);
                },
            }
        }

        /// Whether both maps hold the same keys with equal values.
        pub fn eql(a: Self, b: Self) bool {
            const left = a.root orelse return b.root == null;
            return eqlRef(left, b.root orelse return false);
        }

        fn eqlRef(a: Ref, b: Ref) bool {
            if (a.eql(b)) return true;
            switch (a) {
                .leaf => |left| {
                    if (b != .leaf) return false;
                    return left.bits == b.leaf.bits and Rules.eql(left.value, b.leaf.value);
                },
                .branch => |left| {
                    if (b != .branch) return false;
                    const right = b.branch;
                    return left.bit == right.bit and left.prefix == right.prefix and
                        eqlRef(left.zero, right.zero) and eqlRef(left.one, right.one);
                },
            }
        }

        /// The entries in ascending order of `Rules.bits`. A later write makes a
        /// new map, so it does not change what a running iterator yields.
        pub const Iterator = struct {
            /// The subtrees not yet visited. Each holds a higher key than the
            /// one above it, and a path has at most one branch for each bit.
            stack: [bit_count + 1]Ref = undefined,
            len: usize = 0,

            pub fn next(self: *Iterator) ?Entry {
                if (self.len == 0) return null;
                self.len -= 1;
                var at = self.stack[self.len];
                while (true) switch (at) {
                    .leaf => |leaf| return .{ .key_ptr = &leaf.key, .value_ptr = &leaf.value },
                    .branch => |branch| {
                        self.stack[self.len] = branch.one;
                        self.len += 1;
                        at = branch.zero;
                    },
                };
            }
        };

        pub fn iterator(self: Self) Iterator {
            var it: Iterator = .{};
            if (self.root) |root| {
                it.stack[0] = root;
                it.len = 1;
            }
            return it;
        }
    };
}

const testing = std.testing;

/// A small lattice with the two properties that the flow values have: a join
/// grows, and a join of a value with itself can still change it (`marked`).
const TestValue = struct {
    set: u8,
    marked: bool = false,
};

const TestRules = struct {
    pub fn bits(key: u32) u32 {
        return key;
    }
    pub fn join(_: std.mem.Allocator, a: TestValue, b: TestValue) std.mem.Allocator.Error!TestValue {
        return .{ .set = a.set | b.set, .marked = true };
    }
    pub fn eql(a: TestValue, b: TestValue) bool {
        return a.set == b.set and a.marked == b.marked;
    }
    pub const same = eql;
};

const TestMap = PersistentMap(u32, TestValue, TestRules);
const ModelMap = std.AutoArrayHashMapUnmanaged(u32, TestValue);

fn expectModel(map: TestMap, model: ModelMap) !void {
    var it = map.iterator();
    var count: usize = 0;
    var previous: ?u32 = null;
    while (it.next()) |entry| : (count += 1) {
        if (previous) |key| try testing.expect(key < entry.key_ptr.*);
        previous = entry.key_ptr.*;
        try testing.expectEqual(model.get(entry.key_ptr.*).?, entry.value_ptr.*);
    }
    try testing.expectEqual(model.count(), count);
    for (model.keys(), model.values()) |key, value| try testing.expectEqual(value, map.get(key).?);
}

test "a persistent map agrees with a hash map over random writes, joins, and copies" {
    const seed: u64 = 0x5eed_0001;
    errdefer std.debug.print("seed {x}\n", .{seed});
    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    var maps: [4]TestMap = @splat(.empty);
    var models: [4]ModelMap = @splat(.empty);
    for (0..4000) |_| {
        const to = random.uintLessThan(usize, maps.len);
        const from = random.uintLessThan(usize, maps.len);
        switch (random.uintLessThan(u8, 8)) {
            0 => {
                maps[to] = maps[from];
                models[to] = try models[from].clone(arena);
            },
            1 => {
                maps[to] = try TestMap.joinWith(arena, maps[to], maps[from]);
                const right = try models[from].clone(arena);
                for (right.keys(), right.values()) |key, value| {
                    const slot = try models[to].getOrPut(arena, key);
                    slot.value_ptr.* = if (slot.found_existing) try TestRules.join(arena, slot.value_ptr.*, value) else value;
                }
            },
            2 => {
                maps[to] = .empty;
                models[to] = .empty;
            },
            else => {
                // Dense keys share long prefixes, and sparse ones use the high bits.
                const key = if (random.boolean()) random.uintLessThan(u32, 64) else random.int(u32);
                const value: TestValue = .{ .set = random.int(u8), .marked = random.boolean() };
                try maps[to].put(arena, key, value);
                try models[to].put(arena, key, value);
            },
        }
        try expectModel(maps[to], models[to]);
        var equal = models[to].count() == models[from].count();
        for (models[to].keys(), models[to].values()) |key, value| {
            const other = models[from].get(key) orelse {
                equal = false;
                break;
            };
            equal = equal and TestRules.eql(value, other);
        }
        try testing.expectEqual(equal, maps[to].eql(maps[from]));
    }
}

test "a write of the held value keeps the map" {
    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    var map: TestMap = .empty;
    try map.put(arena, 1, .{ .set = 1 });
    try map.put(arena, 2, .{ .set = 2 });
    const before = map;
    try map.put(arena, 2, .{ .set = 2 });
    try testing.expect(map.same(before));
    try map.put(arena, 2, .{ .set = 3 });
    try testing.expect(!map.same(before));
    try testing.expectEqual(@as(u8, 2), before.get(2).?.set);
}

test "a join of a map with itself joins every value with itself" {
    var arena_owner = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_owner.deinit();
    const arena = arena_owner.allocator();

    var map: TestMap = .empty;
    try map.put(arena, 1, .{ .set = 1, .marked = true });
    try map.put(arena, 2, .{ .set = 2 });
    const once = try TestMap.joinWith(arena, map, map);
    try testing.expect(once.get(2).?.marked);
    try testing.expect(!once.eql(map));
    try testing.expect((try TestMap.joinWith(arena, map, map)).same(once));
    try testing.expect((try TestMap.joinWith(arena, once, once)).same(once));
    try testing.expect((try TestMap.joinWith(arena, map, once)).same(once));
    try testing.expect((try TestMap.joinWith(arena, once, map)).same(once));
}
