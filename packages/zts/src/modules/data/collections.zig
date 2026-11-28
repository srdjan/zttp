//! zttp:collections - the pure operations over `Dict<K, V>` (spec 6.2).
//!
//! Zero capabilities and no state: every export reads its arguments and
//! returns a new value. `dictSet` and `dictRemove` return new dictionaries, so
//! a Dict a caller still holds is never changed underneath it.
//!
//! The module lives on this side of the package boundary rather than in
//! `packages/modules/src/` because a Dict is an engine value kind: minting one
//! needs `object.JSObject.createDict`, which the SDK does not expose and should
//! not - the SDK's surface is for modules built out of values that already
//! exist.

const std = @import("std");
const context = @import("../../context.zig");
const value = @import("../../value.zig");
const object = @import("../../object.zig");
const dict = @import("../../dict.zig");
const util = @import("../internal/util.zig");
const mb = @import("../../module_binding.zig");
const helpers = @import("../../builtins/helpers.zig");

const JSValue = value.JSValue;
const JSObject = object.JSObject;

// Every export is `replay_pure`: its result depends only on its arguments,
// with no read of host or non-deterministic state, so running it live during
// replay is hermetic. Without the opt-in a handler test would see `undefined`
// from every one of them, which is what a replay stub returns when no I/O was
// recorded - and there is no I/O here to record.
//
// The same fact is why every export but two declares `derives_from_args`: a
// dictionary holds what was put in it, so a value that came in as an argument
// comes back out. `dictEmpty` has no argument to derive from, and `dictHas`
// answers a presence question rather than handing back the value.
pub const binding = mb.ModuleBinding{
    .specifier = "zttp:collections",
    .name = "collections",
    .required_capabilities = &.{},
    .exports = &.{
        .{ .name = "dictEmpty", .func = dictEmptyNative, .arg_count = 0, .required_arg_count = 0, .effect = .none, .returns = .dict, .param_types = &.{}, .laws = &.{.pure}, .replay_pure = true },
        .{ .name = "dictFromEntries", .func = dictFromEntriesNative, .arg_count = 1, .effect = .none, .returns = .result, .param_types = &.{.object}, .param_names = &.{"entries"}, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictGet", .func = dictGetNative, .arg_count = 2, .effect = .none, .returns = .unknown, .param_types = &.{ .dict, .unknown }, .param_names = &.{ "dict", "key" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictSet", .func = dictSetNative, .arg_count = 3, .effect = .none, .returns = .dict, .param_types = &.{ .dict, .unknown, .unknown }, .param_names = &.{ "dict", "key", "value" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictRemove", .func = dictRemoveNative, .arg_count = 2, .effect = .none, .returns = .dict, .param_types = &.{ .dict, .unknown }, .param_names = &.{ "dict", "key" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictHas", .func = dictHasNative, .arg_count = 2, .effect = .none, .returns = .boolean, .param_types = &.{ .dict, .unknown }, .param_names = &.{ "dict", "key" }, .laws = &.{.pure}, .replay_pure = true },
        .{ .name = "dictEntries", .func = dictEntriesNative, .arg_count = 1, .effect = .none, .returns = .object, .param_types = &.{.dict}, .param_names = &.{"dict"}, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictMapValues", .func = dictMapValuesNative, .arg_count = 2, .effect = .none, .returns = .dict, .param_types = &.{ .dict, .object }, .param_names = &.{ "dict", "fn" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictFilter", .func = dictFilterNative, .arg_count = 2, .effect = .none, .returns = .dict, .param_types = &.{ .dict, .object }, .param_names = &.{ "dict", "predicate" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
        .{ .name = "dictFold", .func = dictFoldNative, .arg_count = 3, .effect = .none, .returns = .unknown, .param_types = &.{ .dict, .object, .unknown }, .param_names = &.{ "dict", "fn", "initial" }, .laws = &.{.pure}, .replay_pure = true, .derives_from_args = true },
    },
};

test "dictFilter rejects a non-boolean predicate result" {
    const testing = std.testing;
    const gc_mod = @import("../../gc.zig");
    const http_mod = @import("../../http.zig");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    const ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const stub = struct {
        fn call(_: *context.Context, _: *JSObject, _: []const JSValue) anyerror!JSValue {
            return JSValue.fromInt(1);
        }
    };
    http_mod.setCallFunctionCallback(ctx, stub.call);
    defer http_mod.clearCallFunctionCallback(ctx);

    const callback = try ctx.createObject(null);
    callback.flags.is_callable = true;
    var values = try dict.empty(ctx);
    values = try dict.set(ctx, values, try ctx.createString("a"), JSValue.fromInt(1));

    const result = try dictFilterNative(@ptrCast(ctx), JSValue.undefined_val, &.{ JSValue.fromPtr(values), callback.toValue() });
    try testing.expect(result.isException());
    try testing.expect(ctx.hasException());
}

test "a malformed entry names itself rather than a duplicate key" {
    // `dictFromEntries([["a", 1], "oops"])` answered
    // `{ kind: "duplicate-key", key: undefined }`. A caller matching on `kind`
    // routed it to the duplicate branch and reported a key that does not
    // exist, while the real defect - an entry that is not a two-element pair -
    // was never named.
    const testing = std.testing;
    const gc_mod = @import("../../gc.zig");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    const ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const good = helpers.createArrayWithPrototype(ctx).?;
    try good.setIndex(ctx.allocator, 0, try ctx.createString("a"));
    try good.setIndex(ctx.allocator, 1, JSValue.fromInt(1));
    const entries = helpers.createArrayWithPrototype(ctx).?;
    try entries.setIndex(ctx.allocator, 0, JSValue.fromPtr(good));
    try entries.setIndex(ctx.allocator, 1, try ctx.createString("oops"));

    const result = try dictFromEntriesNative(@ptrCast(ctx), JSValue.undefined_val, &.{JSValue.fromPtr(entries)});
    const outer = helpers.getObject(result).?;
    try testing.expect(!outer.inline_slots[JSObject.Slots.RESULT_IS_OK].isTrue());

    const payload = helpers.getObject(outer.inline_slots[JSObject.Slots.RESULT_VALUE]).?;
    const pool = ctx.hidden_class_pool.?;
    const kind = payload.getProperty(pool, try ctx.atoms.intern("kind")).?;
    try testing.expectEqualStrings("malformed-entry", helpers.getStringDataCtx(kind, ctx).?);
    const index = payload.getProperty(pool, try ctx.atoms.intern("index")).?;
    try testing.expectEqual(@as(i32, 1), index.getInt());
}

fn dictArg(args: []const JSValue, index: usize) ?*JSObject {
    if (args.len <= index) return null;
    return dict.asDict(args[index]);
}

fn argAt(args: []const JSValue, index: usize) JSValue {
    if (args.len <= index) return JSValue.undefined_val;
    return args[index];
}

fn dictEmptyNative(ctx_ptr: *anyopaque, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const out = try dict.empty(ctx);
    return JSValue.fromPtr(out);
}

/// `dictFromEntries(entries)`: a duplicate key is the caller's error, not a
/// silent last-wins. Spec 6.2 separates this from the `dictEmpty` plus
/// `dictSet` fold on exactly that behavior, so the two are never
/// interchangeable.
fn dictFromEntriesNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    if (args.len == 0 or !args[0].isObject()) return helpers.createResultErr(ctx, JSValue.undefined_val);
    const entries = JSObject.fromValue(args[0]);
    if (entries.class_id != .array) return helpers.createResultErr(ctx, JSValue.undefined_val);

    // Built in place, as `json_mod.zig` builds an object: `dict.set` would scan
    // and copy the whole Dict per entry. `seen` answers the duplicate question
    // with the `sameValueZero` rule in one hash lookup.
    const out = try dict.empty(ctx);
    var seen: dict.KeySet = .{};
    defer seen.deinit(ctx.scratchAllocator());
    const len = entries.getArrayLength();
    var written: u32 = 0;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const pair_val = entries.getIndex(i) orelse JSValue.undefined_val;
        // A malformed entry is not a duplicate key. Reporting one as the other
        // sends a caller matching on `kind` to the duplicate branch to name a
        // key that does not exist, while the real defect - an entry that is
        // not a two-element pair - is never said out loud.
        if (!pair_val.isObject()) return malformedEntryError(ctx, i);
        const pair = JSObject.fromValue(pair_val);
        if (pair.class_id != .array or pair.getArrayLength() < 2) {
            return malformedEntryError(ctx, i);
        }
        const key = pair.getIndex(0) orelse JSValue.undefined_val;
        const val = pair.getIndex(1) orelse JSValue.undefined_val;
        if (!try seen.insert(ctx.scratchAllocator(), key)) return duplicateKeyError(ctx, key);
        try out.setDictEntry(ctx.allocator, written, key, val);
        written += 1;
        out.setDictCount(written);
    }
    return helpers.createResultOk(ctx, JSValue.fromPtr(out));
}

/// `{ kind: "malformed-entry", index }` for an element that is not a
/// two-element pair. Spec 6.2 names `duplicate-key` and nothing else for this
/// export, so this member is added here rather than borrowed from it: a closed
/// taxonomy is only closed if each member means one thing.
fn malformedEntryError(ctx: *context.Context, index: u32) JSValue {
    const pool = ctx.hidden_class_pool orelse return helpers.createResultErr(ctx, JSValue.undefined_val);
    const obj = ctx.createObject(null) catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const kind_text = ctx.createString("malformed-entry") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const kind_atom = ctx.atoms.intern("kind") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const index_atom = ctx.atoms.intern("index") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    obj.setProperty(ctx.allocator, pool, kind_atom, kind_text) catch {};
    obj.setProperty(ctx.allocator, pool, index_atom, JSValue.fromInt(@intCast(index))) catch {};
    return helpers.createResultErr(ctx, JSValue.fromPtr(obj));
}

/// `{ kind: "duplicate-key", key }`, the error shape spec 6.2 declares.
fn duplicateKeyError(ctx: *context.Context, key: JSValue) JSValue {
    const pool = ctx.hidden_class_pool orelse return helpers.createResultErr(ctx, JSValue.undefined_val);
    const obj = ctx.createObject(null) catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const kind_text = ctx.createString("duplicate-key") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const kind_atom = ctx.atoms.intern("kind") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    const key_atom = ctx.atoms.intern("key") catch return helpers.createResultErr(ctx, JSValue.undefined_val);
    obj.setProperty(ctx.allocator, pool, kind_atom, kind_text) catch {};
    obj.setProperty(ctx.allocator, pool, key_atom, key) catch {};
    return helpers.createResultErr(ctx, JSValue.fromPtr(obj));
}

fn dictGetNative(_: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    return dict.get(d, argAt(args, 1));
}

fn dictSetNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const out = try dict.set(ctx, d, argAt(args, 1), argAt(args, 2));
    return JSValue.fromPtr(out);
}

fn dictRemoveNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const out = try dict.remove(ctx, d, argAt(args, 1));
    return JSValue.fromPtr(out);
}

fn dictHasNative(_: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const d = dictArg(args, 0) orelse return JSValue.false_val;
    return if (dict.has(d, argAt(args, 1))) JSValue.true_val else JSValue.false_val;
}

fn dictEntriesNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const out = helpers.createArrayWithPrototype(ctx) orelse return JSValue.undefined_val;

    const total = dict.count(d);
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const pair = helpers.createArrayWithPrototype(ctx) orelse return JSValue.undefined_val;
        try pair.setIndex(ctx.allocator, 0, dict.keyAt(d, i));
        try pair.setIndex(ctx.allocator, 1, dict.valueAt(d, i));
        try out.setIndex(ctx.allocator, i, JSValue.fromPtr(pair));
    }
    return JSValue.fromPtr(out);
}

/// The three callback-taking exports run their callback once per entry in
/// insertion order and return a `Dict` rather than a `Result`: a
/// transformation of an existing dictionary cannot produce a duplicate key, so
/// there is no impossible error for the caller to handle.
fn dictMapValuesNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const callback = helpers.getCallbackArg(args[1..]) orelse return JSValue.undefined_val;
    const call_fn = helpers.getCallFn(ctx) orelse return JSValue.undefined_val;

    // The input keys are unique, so each result entry is appended in place.
    // No collection runs inside the callback (`minorGC` runs between
    // requests), and the GC scans every slot of a Dict whatever its count.
    const out = try dict.empty(ctx);
    const total = dict.count(d);
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const key = dict.keyAt(d, i);
        const mapped = try helpers.invokeCallback(ctx, call_fn, callback, &.{ dict.valueAt(d, i), key });
        try out.setDictEntry(ctx.allocator, i, key, mapped);
        out.setDictCount(i + 1);
    }
    return JSValue.fromPtr(out);
}

fn dictFilterNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const callback = helpers.getCallbackArg(args[1..]) orelse return JSValue.undefined_val;
    const call_fn = helpers.getCallFn(ctx) orelse return JSValue.undefined_val;

    const out = try dict.empty(ctx);
    var kept: u32 = 0;
    const total = dict.count(d);
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        const key = dict.keyAt(d, i);
        const val = dict.valueAt(d, i);
        const keep = try helpers.invokeCallback(ctx, call_fn, callback, &.{ val, key });
        const keep_bool = keep.toConditionBool() orelse
            return util.throwError(ctx, "TypeError", "dictFilter predicate must return boolean");
        if (keep_bool) {
            try out.setDictEntry(ctx.allocator, kept, key, val);
            kept += 1;
            out.setDictCount(kept);
        }
    }
    return JSValue.fromPtr(out);
}

fn dictFoldNative(ctx_ptr: *anyopaque, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx = util.castContext(ctx_ptr);
    const d = dictArg(args, 0) orelse return JSValue.undefined_val;
    const callback = helpers.getCallbackArg(args[1..]) orelse return JSValue.undefined_val;
    const call_fn = helpers.getCallFn(ctx) orelse return JSValue.undefined_val;

    var acc = argAt(args, 2);
    const total = dict.count(d);
    var i: u32 = 0;
    while (i < total) : (i += 1) {
        acc = try helpers.invokeCallback(ctx, call_fn, callback, &.{ acc, dict.valueAt(d, i), dict.keyAt(d, i) });
    }
    return acc;
}

test "dictFromEntries handles sparse array safely without OOB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const gc_mod = @import("../../gc.zig");

    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    const ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const sparse = try ctx.createArray();
    sparse.setArrayLength(10);
    const res = try dictFromEntriesNative(ctx, JSValue.undefined_val, &.{sparse.toValue()});
    const res_obj = JSObject.fromValue(res);
    try std.testing.expect(res_obj.inline_slots[JSObject.Slots.RESULT_IS_OK].isFalse());
}

// ---------------------------------------------------------------------------
// Behavior pins and the growth check
// ---------------------------------------------------------------------------

const http_types = @import("../../http.zig");
const gc_types = @import("../../gc.zig");

/// Counts what a caller asks of the allocator. The growth test reads the
/// counters before and after one export call and compares two input sizes.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    bytes: usize = 0,
    calls: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.bytes += len;
        self.calls += 1;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ptr));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

const Harness = struct {
    arena: std.heap.ArenaAllocator,
    counter: CountingAllocator,
    gc_state: gc_types.GC,
    ctx: *context.Context,
};

fn newHarness() !*Harness {
    const h = try std.testing.allocator.create(Harness);
    errdefer std.testing.allocator.destroy(h);
    h.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer h.arena.deinit();
    h.counter = .{ .backing = h.arena.allocator() };
    h.gc_state = try gc_types.GC.init(h.arena.allocator(), .{ .nursery_size = 8192 });
    errdefer h.gc_state.deinit();
    h.ctx = try context.Context.init(h.counter.allocator(), &h.gc_state, .{});
    return h;
}

fn freeHarness(h: *Harness) void {
    h.ctx.deinit();
    h.gc_state.deinit();
    h.arena.deinit();
    std.testing.allocator.destroy(h);
}

fn pairOf(ctx: *context.Context, key: JSValue, val: JSValue) !JSValue {
    const pair = helpers.createArrayWithPrototype(ctx).?;
    try pair.setIndex(ctx.allocator, 0, key);
    try pair.setIndex(ctx.allocator, 1, val);
    return JSValue.fromPtr(pair);
}

fn entriesOf(ctx: *context.Context, items: []const JSValue) !JSValue {
    const arr = helpers.createArrayWithPrototype(ctx).?;
    for (items, 0..) |item, i| try arr.setIndex(ctx.allocator, @intCast(i), item);
    return JSValue.fromPtr(arr);
}

/// `n` distinct integer keys, entry `i` is `[i, i]`.
fn sequentialEntries(ctx: *context.Context, n: u32) !JSValue {
    const arr = helpers.createArrayWithPrototype(ctx).?;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const v = JSValue.fromInt(@intCast(i));
        try arr.setIndex(ctx.allocator, i, try pairOf(ctx, v, v));
    }
    return JSValue.fromPtr(arr);
}

fn callFromEntries(ctx: *context.Context, entries: JSValue) !JSValue {
    return dictFromEntriesNative(@ptrCast(ctx), JSValue.undefined_val, &.{entries});
}

/// `ok` for an Ok result, else `<kind>` or `<kind>@<index>` of the error.
fn describeResult(ctx: *context.Context, result: JSValue) ![]u8 {
    const outer = helpers.getObject(result).?;
    if (outer.inline_slots[JSObject.Slots.RESULT_IS_OK].isTrue()) return std.testing.allocator.dupe(u8, "ok");
    const payload = helpers.getObject(outer.inline_slots[JSObject.Slots.RESULT_VALUE]).?;
    const pool = ctx.hidden_class_pool.?;
    const kind = payload.getProperty(pool, try ctx.atoms.intern("kind")).?;
    const kind_text = helpers.getStringDataCtx(kind, ctx).?;
    const index = payload.getProperty(pool, try ctx.atoms.intern("index")) orelse
        return std.testing.allocator.dupe(u8, kind_text);
    return std.fmt.allocPrint(std.testing.allocator, "{s}@{d}", .{ kind_text, index.getInt() });
}

fn renderKey(buf: *std.ArrayList(u8), key: JSValue) !void {
    if (helpers.getStringData(key)) |text| {
        try buf.appendSlice(std.testing.allocator, text);
    } else {
        try buf.print(std.testing.allocator, "{d}", .{key.toNumber().?});
    }
}

/// `k=v,k=v` for the Dict in insertion order.
fn renderDict(d: *const JSObject) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(std.testing.allocator);
    var i: u32 = 0;
    while (i < dict.count(d)) : (i += 1) {
        if (i > 0) try buf.append(std.testing.allocator, ',');
        try renderKey(&buf, dict.keyAt(d, i));
        try buf.append(std.testing.allocator, '=');
        try renderKey(&buf, dict.valueAt(d, i));
    }
    return buf.toOwnedSlice(std.testing.allocator);
}

fn renderResultDict(result: JSValue) ![]u8 {
    const outer = helpers.getObject(result).?;
    return renderDict(dict.asDict(outer.inline_slots[JSObject.Slots.RESULT_VALUE]).?);
}

fn expectDescribed(h: *Harness, expected: []const u8, entries: JSValue) !void {
    const text = try describeResult(h.ctx, try callFromEntries(h.ctx, entries));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "dictFromEntries treats two NaN keys as one duplicate" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    const nan = JSValue.fromFloat(std.math.nan(f64));
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, nan, JSValue.fromInt(0)),
        try pairOf(ctx, nan, JSValue.fromInt(1)),
    }));
}

test "dictFromEntries treats integer 1 and float 1.0 as one key" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, JSValue.fromInt(1), JSValue.fromInt(0)),
        try pairOf(ctx, JSValue.fromFloat(1.0), JSValue.fromInt(1)),
    }));
}

test "dictFromEntries treats +0 and -0 as one key" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, JSValue.fromFloat(0.0), JSValue.fromInt(0)),
        try pairOf(ctx, JSValue.fromFloat(-0.0), JSValue.fromInt(1)),
    }));
}

test "dictFromEntries treats equal strings as one key and distinct strings as two" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(0)),
        try pairOf(ctx, try ctx.createString("b"), JSValue.fromInt(1)),
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(2)),
    }));
    try expectDescribed(h, "ok", try entriesOf(ctx, &.{
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(0)),
        try pairOf(ctx, try ctx.createString("A"), JSValue.fromInt(1)),
        try pairOf(ctx, JSValue.fromInt(7), JSValue.fromInt(2)),
        try pairOf(ctx, try ctx.createString("7"), JSValue.fromInt(3)),
    }));
}

test "dictFromEntries reports a malformed entry before a later duplicate" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    try expectDescribed(h, "malformed-entry@1", try entriesOf(ctx, &.{
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(0)),
        try ctx.createString("oops"),
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(1)),
    }));
}

test "dictFromEntries reports a duplicate before a later malformed entry" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(0)),
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(1)),
        try ctx.createString("oops"),
    }));
}

test "dictFromEntries keeps insertion order" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    const entries = try entriesOf(ctx, &.{
        try pairOf(ctx, try ctx.createString("b"), JSValue.fromInt(1)),
        try pairOf(ctx, JSValue.fromInt(9), JSValue.fromInt(2)),
        try pairOf(ctx, try ctx.createString("a"), JSValue.fromInt(3)),
    });
    const text = try renderResultDict(try callFromEntries(ctx, entries));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("b=1,9=2,a=3", text);
}

const call_stub = struct {
    fn times10(_: *context.Context, _: *JSObject, args: []const JSValue) anyerror!JSValue {
        return JSValue.fromInt(args[0].getInt() * 10);
    }
    fn greaterThanOne(_: *context.Context, _: *JSObject, args: []const JSValue) anyerror!JSValue {
        return if (args[0].getInt() > 1) JSValue.true_val else JSValue.false_val;
    }
};

fn threeEntryDict(ctx: *context.Context) !*JSObject {
    var d = try dict.empty(ctx);
    d = try dict.set(ctx, d, try ctx.createString("c"), JSValue.fromInt(1));
    d = try dict.set(ctx, d, try ctx.createString("a"), JSValue.fromInt(3));
    d = try dict.set(ctx, d, try ctx.createString("b"), JSValue.fromInt(2));
    return d;
}

test "dictMapValues keeps entry order" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    http_types.setCallFunctionCallback(ctx, call_stub.times10);
    defer http_types.clearCallFunctionCallback(ctx);
    const callback = try ctx.createObject(null);
    callback.flags.is_callable = true;

    const d = try threeEntryDict(ctx);
    const result = try dictMapValuesNative(@ptrCast(ctx), JSValue.undefined_val, &.{ JSValue.fromPtr(d), callback.toValue() });
    const text = try renderDict(dict.asDict(result).?);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("c=10,a=30,b=20", text);
}

test "dictFilter keeps the order of the kept entries" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    http_types.setCallFunctionCallback(ctx, call_stub.greaterThanOne);
    defer http_types.clearCallFunctionCallback(ctx);
    const callback = try ctx.createObject(null);
    callback.flags.is_callable = true;

    const d = try threeEntryDict(ctx);
    const result = try dictFilterNative(@ptrCast(ctx), JSValue.undefined_val, &.{ JSValue.fromPtr(d), callback.toValue() });
    const text = try renderDict(dict.asDict(result).?);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a=3,b=2", text);
}

/// Bytes the allocator is asked for by one `dictFromEntries` call over `n`
/// distinct keys. The entries are built before the counter is read.
fn bytesForFromEntries(n: u32) !usize {
    const h = try newHarness();
    defer freeHarness(h);
    const entries = try sequentialEntries(h.ctx, n);
    const before = h.counter.bytes;
    const text = try describeResult(h.ctx, try callFromEntries(h.ctx, entries));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("ok", text);
    return h.counter.bytes - before;
}

test "dictFromEntries allocation grows linearly with the entry count" {
    const small = try bytesForFromEntries(1000);
    const large = try bytesForFromEntries(2000);
    // Doubling the input doubles linear work. Quadratic work quadruples it.
    // The bound is large * 100 <= small * 300, a ratio of at most 3.
    try std.testing.expect(large * 100 <= small * 300);
}

test "dictFromEntries compares object, null, and boolean keys by strictEquals" {
    const h = try newHarness();
    defer freeHarness(h);
    const ctx = h.ctx;
    const first = try ctx.createObject(null);
    const second = try ctx.createObject(null);
    try expectDescribed(h, "ok", try entriesOf(ctx, &.{
        try pairOf(ctx, first.toValue(), JSValue.fromInt(0)),
        try pairOf(ctx, second.toValue(), JSValue.fromInt(1)),
        try pairOf(ctx, JSValue.null_val, JSValue.fromInt(2)),
        try pairOf(ctx, JSValue.true_val, JSValue.fromInt(3)),
        try pairOf(ctx, JSValue.false_val, JSValue.fromInt(4)),
    }));
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, first.toValue(), JSValue.fromInt(0)),
        try pairOf(ctx, second.toValue(), JSValue.fromInt(1)),
        try pairOf(ctx, first.toValue(), JSValue.fromInt(2)),
    }));
    try expectDescribed(h, "duplicate-key", try entriesOf(ctx, &.{
        try pairOf(ctx, JSValue.null_val, JSValue.fromInt(0)),
        try pairOf(ctx, JSValue.null_val, JSValue.fromInt(1)),
    }));
}
