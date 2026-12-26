const std = @import("std");
const h = @import("helpers.zig");

const value = h.value;
const object = h.object;
const context = h.context;
const string = h.string;
const dict_mod = @import("../dict.zig");
const json_utils = @import("zts-base").json_utils;

const createResultOk = h.createResultOk;
const createResultErr = h.createResultErr;
const getStringDataCtx = h.getStringDataCtx;

// ============================================================================
// JSON methods
// ============================================================================

/// JSON.parse(text) - Parse JSON string to JS value (standard behavior)
/// Returns parsed value or undefined on error
pub fn jsonParse(ctx: *context.Context, this: value.JSValue, args: []const value.JSValue) value.JSValue {
    _ = this;
    if (args.len == 0) return value.JSValue.undefined_val;

    const str_val = args[0];
    const text = getStringDataCtx(str_val, ctx) orelse return value.JSValue.undefined_val;

    return parseJsonValue(ctx, text) catch value.JSValue.undefined_val;
}

/// JSON.tryParse(text) - Parse JSON string to JS value, returns Result
/// Returns Result.ok(value) on success, Result.err(message) on failure
pub fn jsonTryParse(ctx: *context.Context, this: value.JSValue, args: []const value.JSValue) value.JSValue {
    _ = this;
    if (args.len == 0) {
        const err_msg = ctx.createStringPtr("JSON.tryParse requires a string argument") catch return value.JSValue.undefined_val;
        return createResultErr(ctx, value.JSValue.fromPtr(err_msg));
    }

    const str_val = args[0];
    const text = getStringDataCtx(str_val, ctx) orelse {
        const err_msg = ctx.createStringPtr("JSON.tryParse argument must be a string") catch return value.JSValue.undefined_val;
        return createResultErr(ctx, value.JSValue.fromPtr(err_msg));
    };

    const parsed = parseJsonValue(ctx, text) catch {
        const err_msg = ctx.createStringPtr("Invalid JSON") catch return value.JSValue.undefined_val;
        return createResultErr(ctx, value.JSValue.fromPtr(err_msg));
    };
    return createResultOk(ctx, parsed);
}

/// JSON.stringify(value) - Convert JS value to JSON string
pub fn jsonStringify(ctx: *context.Context, this: value.JSValue, args: []const value.JSValue) value.JSValue {
    _ = this;
    if (args.len == 0) return value.JSValue.undefined_val;

    const val = args[0];

    const json_js = valueToJsonString(ctx, val) catch |err| switch (err) {
        error.NonStringDictKey => {
            ctx.throwException(value.JSValue.exception_val);
            return value.JSValue.undefined_val;
        },
        else => return value.JSValue.undefined_val,
    };
    return value.JSValue.fromPtr(json_js);
}

// ============================================================================
// JSON writer
// ============================================================================

const JsonWriteError = std.Io.Writer.Error || error{ JsonDepthExceeded, NonStringDictKey };

/// Estimate JSON size for buffer pre-allocation
fn estimateJsonSize(val: value.JSValue) usize {
    if (val.isObject()) {
        const obj = object.JSObject.fromValue(val);
        if (obj.class_id == .array) {
            return 32 + obj.getArrayLength() * 16;
        }
        // Conservative estimate for objects (property count not directly accessible)
        return 256;
    }
    if (val.isString()) {
        const str = val.toPtr(string.JSString);
        return str.len + 2; // quotes
    }
    return 32;
}

/// Fast integer to string writing (avoids format string parsing overhead)
fn writeInt(writer: *std.Io.Writer, val: i32) JsonWriteError!void {
    var n: u32 = if (val < 0)
        @intCast(-@as(i64, val))
    else
        @intCast(val);
    var buf: [12]u8 = undefined; // -2147483648 is 11 chars + null
    var i: usize = buf.len;

    const negative = val < 0;

    // Write digits in reverse
    if (n == 0) {
        i -= 1;
        buf[i] = '0';
    } else {
        while (n > 0) {
            i -= 1;
            buf[i] = @intCast((n % 10) + '0');
            n /= 10;
        }
    }

    if (negative) {
        i -= 1;
        buf[i] = '-';
    }

    try writer.writeAll(buf[i..]);
}

pub fn resetSerializationWriter(aw: *std.Io.Writer.Allocating) void {
    const retain_limit = 64 * 1024;
    if (aw.writer.buffer.len <= retain_limit) {
        aw.clearRetainingCapacity();
        return;
    }
    const allocator = aw.allocator;
    aw.deinit();
    aw.* = .init(allocator);
}

/// Convert a JSValue to a JS string using the reusable JSON buffer.
pub fn valueToJsonString(ctx: *context.Context, val: value.JSValue) !*string.JSString {
    const aw = &ctx.json_writer;
    defer resetSerializationWriter(aw);
    try aw.ensureTotalCapacity(estimateJsonSize(val));
    try writeJsonDepth(ctx, val, &aw.writer, 0);
    return try ctx.createStringPtr(aw.written());
}

/// Maximum object/array nesting depth that the writer accepts.
const JSON_MAX_DEPTH: u32 = 512;

fn writeJsonDepth(ctx: *context.Context, val: value.JSValue, writer: *std.Io.Writer, depth: u32) JsonWriteError!void {
    if (depth >= JSON_MAX_DEPTH) return error.JsonDepthExceeded;
    return writeJson(ctx, val, writer, depth);
}

pub fn writeJson(ctx: *context.Context, val: value.JSValue, writer: *std.Io.Writer, depth: u32) JsonWriteError!void {
    if (val.isNull()) {
        try writer.writeAll("null");
    } else if (val.isUndefined()) {
        try writer.writeAll("null");
    } else if (val.isTrue()) {
        try writer.writeAll("true");
    } else if (val.isFalse()) {
        try writer.writeAll("false");
    } else if (val.isInt()) {
        try writeInt(writer, val.getInt());
    } else if (val.isFloat64()) {
        const f = val.getFloat64();
        // Handle special float values
        if (std.math.isNan(f) or std.math.isInf(f)) {
            try writer.writeAll("null");
        } else {
            try writer.print("{d}", .{f});
        }
    } else if (val.isAnyString()) {
        // Handle all string types: flat strings and slices
        const data = blk: {
            if (val.isString()) {
                break :blk val.toPtr(string.JSString).data();
            } else {
                // String slice
                const slice = val.toPtr(string.SliceString);
                break :blk slice.data();
            }
        };
        try json_utils.writeJsonString(writer, data);
    } else if (val.isObject()) {
        const obj = object.JSObject.fromValue(val);
        // A Dict keeps its entries in the object's own slots and carries no
        // hidden-class properties, so the property walk below saw an empty
        // object and served `{}` - every key and value dropped, with a 200 and
        // no diagnostic. `stringifyJson` in `modules/data/json_mod.zig` has
        // always handled the class; this is the second encoder, and it did
        // not. Spec 6.4 encodes a string-keyed Dict in insertion order.
        if (obj.class_id == .dict) {
            try writer.writeByte('{');
            const total = dict_mod.count(obj);
            var written: u32 = 0;
            var i: u32 = 0;
            while (i < total) : (i += 1) {
                const key = dict_mod.keyAt(obj, i);
                // A non-string key has no JSON spelling. Skipping it would be
                // the same silent loss this arm exists to end, so the whole
                // encode fails and the caller sees it.
                if (!key.isAnyString()) return JsonWriteError.NonStringDictKey;
                if (written > 0) try writer.writeByte(',');
                written += 1;
                try writeJsonDepth(ctx, key, writer, depth + 1);
                try writer.writeByte(':');
                try writeJsonDepth(ctx, dict_mod.valueAt(obj, i), writer, depth + 1);
            }
            try writer.writeByte('}');
            return;
        }
        if (obj.class_id == .array) {
            try writer.writeByte('[');
            const len = obj.getArrayLength();
            for (0..len) |i| {
                if (i > 0) try writer.writeByte(',');
                // Use getIndex for array elements (stored in inline_slots[1..])
                if (obj.getIndex(@intCast(i))) |elem| {
                    try writeJsonDepth(ctx, elem, writer, depth + 1);
                } else {
                    try writer.writeAll("null");
                }
            }
            try writer.writeByte(']');
        } else {
            try writer.writeByte('{');
            var first = true;

            // Get properties from the pool using SoA layout
            const pool = ctx.hidden_class_pool orelse {
                try writer.writeByte('}');
                return;
            };
            const class_idx = obj.hidden_class_idx;
            if (!class_idx.isNone()) {
                const idx = class_idx.toInt();
                if (idx < pool.count) {
                    const prop_count = pool.property_counts.items[idx];
                    if (prop_count > 0) {
                        const start = pool.properties_starts.items[idx];
                        if (start + prop_count > pool.property_names.items.len or
                            start + prop_count > pool.property_offsets.items.len)
                        {
                            try writer.writeByte('}');
                            return;
                        }
                        const names = pool.property_names.items[start..][0..prop_count];
                        const offsets = pool.property_offsets.items[start..][0..prop_count];

                        for (names, offsets) |prop_name, prop_offset| {
                            const v = obj.getSlot(prop_offset);
                            if (v.isUndefined()) continue;

                            // Get property name from atom table
                            const name = ctx.atoms.getName(prop_name) orelse continue;

                            if (!first) try writer.writeByte(',');
                            first = false;

                            try json_utils.writeJsonString(writer, name);
                            try writer.writeByte(':');
                            try writeJsonDepth(ctx, v, writer, depth + 1);
                        }
                    }
                }
            }
            try writer.writeByte('}');
        }
    } else {
        try writer.writeAll("null");
    }
}

// ============================================================================
// JSON Error
// ============================================================================

pub const JsonError = error{ InvalidJson, UnexpectedEof, OutOfMemory, NoRootClass, ArenaObjectEscape, NoHiddenClassPool };

// ============================================================================
// JSON Shape Cache - Avoids hidden class transitions in JSON.parse
// ============================================================================

const JSON_SHAPE_MAX_PROPS = object.HiddenClassPool.JSON_SHAPE_MAX_PROPS;

/// Build a hidden class with all properties in one go
fn buildClassForAtoms(pool: *object.HiddenClassPool, atoms: []const object.Atom) !object.HiddenClassIndex {
    var class_idx = pool.getEmptyClass();
    for (atoms) |atom| {
        class_idx = try pool.addProperty(class_idx, atom);
    }
    return class_idx;
}

/// Skip JSON whitespace characters (space, newline, carriage return, tab)
inline fn skipJsonWhitespace(text: []const u8, pos: *usize) void {
    while (pos.* < text.len) {
        switch (text[pos.*]) {
            ' ', '\n', '\r', '\t' => pos.* += 1,
            else => break,
        }
    }
}

/// Maximum object/array nesting depth. Each level consumes a native stack
/// frame (parseJsonValueAt -> parseJsonObject/Array -> parseJsonValueAt), and
/// JSON.parse / zttp:decodeJson both run on attacker-controlled request
/// bodies, so an unbounded recursion is a worker-crash DoS that no `catch` can
/// recover (it is a SIGSEGV, not a Zig error).
const MAX_JSON_DEPTH: u16 = 512;

/// Parse a JSON value from text
pub fn parseJsonValue(ctx: *context.Context, text: []const u8) JsonError!value.JSValue {
    var pos: usize = 0;
    const result = try parseJsonValueAt(ctx, text, &pos, 0);
    skipJsonWhitespace(text, &pos);
    if (pos != text.len) return error.InvalidJson;
    return result;
}

/// Parse JSON value at position
fn parseJsonValueAt(ctx: *context.Context, text: []const u8, pos: *usize, depth: u16) JsonError!value.JSValue {
    if (depth > MAX_JSON_DEPTH) return error.InvalidJson;

    skipJsonWhitespace(text, pos);

    if (pos.* >= text.len) return error.UnexpectedEof;

    const c = text[pos.*];

    // Object
    if (c == '{') {
        return parseJsonObject(ctx, text, pos, depth);
    }

    // Array
    if (c == '[') {
        return parseJsonArray(ctx, text, pos, depth);
    }

    // String
    if (c == '"') {
        return parseJsonString(ctx, text, pos);
    }

    // Number
    if (c == '-' or (c >= '0' and c <= '9')) {
        return parseJsonNumber(text, pos);
    }

    // true
    if (text.len >= pos.* + 4 and std.mem.eql(u8, text[pos.*..][0..4], "true")) {
        pos.* += 4;
        return value.JSValue.true_val;
    }

    // false
    if (text.len >= pos.* + 5 and std.mem.eql(u8, text[pos.*..][0..5], "false")) {
        pos.* += 5;
        return value.JSValue.false_val;
    }

    // null
    if (text.len >= pos.* + 4 and std.mem.eql(u8, text[pos.*..][0..4], "null")) {
        pos.* += 4;
        return value.JSValue.null_val;
    }

    return error.InvalidJson;
}

/// Parse JSON object with shape caching
/// Buffers properties first, then creates object with cached shape to avoid hidden class transitions
fn parseJsonObject(ctx: *context.Context, text: []const u8, pos: *usize, depth: u16) JsonError!value.JSValue {
    pos.* += 1; // skip '{'

    skipJsonWhitespace(text, pos);

    // Empty object fast path
    if (pos.* < text.len and text[pos.*] == '}') {
        pos.* += 1;
        const obj = try ctx.createObject(null);
        return obj.toValue();
    }

    // Buffer for collecting properties before object creation
    var atoms: [JSON_SHAPE_MAX_PROPS]object.Atom = undefined;
    var values: [JSON_SHAPE_MAX_PROPS]value.JSValue = undefined;
    var prop_count: usize = 0;

    // Parse all properties into buffer
    var closed = false;
    while (pos.* < text.len) {
        skipJsonWhitespace(text, pos);

        // Parse key directly to atom (avoids JSString allocation)
        if (pos.* >= text.len or text[pos.*] != '"') return error.InvalidJson;
        const atom = try parseJsonKey(ctx, text, pos);

        skipJsonWhitespace(text, pos);

        // Expect ':'
        if (pos.* >= text.len or text[pos.*] != ':') return error.InvalidJson;
        pos.* += 1;

        // Parse value
        const val = try parseJsonValueAt(ctx, text, pos, depth + 1);

        if (findAtomIndex(atoms[0..prop_count], atom)) |existing| {
            values[existing] = val;
        } else if (prop_count < JSON_SHAPE_MAX_PROPS) {
            atoms[prop_count] = atom;
            values[prop_count] = val;
            prop_count += 1;
        } else {
            // Overflow: fall back to slow path for remaining properties
            // First create object with buffered properties
            const pool = ctx.hidden_class_pool orelse return error.NoHiddenClassPool;
            const class_idx = pool.lookupJsonShape(atoms[0..prop_count]) orelse
                try buildClassForAtoms(pool, atoms[0..prop_count]);

            const obj = try ctx.createObjectWithClass(class_idx, ctx.object_prototype);
            for (0..prop_count) |i| {
                obj.setSlot(@intCast(i), values[i]);
            }

            // Add overflow property via slow path
            try ctx.setPropertyChecked(obj, atom, val);

            // Continue with slow path for any remaining properties
            skipJsonWhitespace(text, pos);
            while (pos.* < text.len and text[pos.*] != '}') {
                if (text[pos.*] == ',') {
                    pos.* += 1;
                    skipJsonWhitespace(text, pos);
                    if (pos.* >= text.len or text[pos.*] != '"') return error.InvalidJson;
                    const a = try parseJsonKey(ctx, text, pos);
                    skipJsonWhitespace(text, pos);
                    if (pos.* >= text.len or text[pos.*] != ':') return error.InvalidJson;
                    pos.* += 1;
                    const v = try parseJsonValueAt(ctx, text, pos, depth + 1);
                    try ctx.setPropertyChecked(obj, a, v);
                    skipJsonWhitespace(text, pos);
                } else {
                    return error.InvalidJson;
                }
            }
            if (pos.* < text.len and text[pos.*] == '}') {
                pos.* += 1;
                return obj.toValue();
            }
            return error.InvalidJson;
        }

        skipJsonWhitespace(text, pos);

        // Check for ',' or '}'
        if (pos.* >= text.len) return error.InvalidJson;
        if (text[pos.*] == '}') {
            pos.* += 1;
            closed = true;
            break;
        }
        if (text[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        return error.InvalidJson;
    }
    if (!closed) return error.InvalidJson;

    // Create object with cached or new shape
    const pool = ctx.hidden_class_pool orelse return error.NoHiddenClassPool;
    const atom_slice = atoms[0..prop_count];

    // Try to find cached shape
    var class_idx = pool.lookupJsonShape(atom_slice);
    if (class_idx == null) {
        // Build new shape and cache it
        class_idx = try buildClassForAtoms(pool, atom_slice);
        pool.cacheJsonShape(atom_slice, class_idx.?);
    }

    // Create object with the shape - no hidden class transitions!
    const obj = try ctx.createObjectWithClass(class_idx.?, ctx.object_prototype);

    // Set all property values directly by slot
    for (0..prop_count) |i| {
        obj.setSlot(@intCast(i), values[i]);
    }

    return obj.toValue();
}

fn findAtomIndex(atoms: []const object.Atom, needle: object.Atom) ?usize {
    for (atoms, 0..) |atom, i| {
        if (atom == needle) return i;
    }
    return null;
}

/// Parse JSON array
fn parseJsonArray(ctx: *context.Context, text: []const u8, pos: *usize, depth: u16) JsonError!value.JSValue {
    pos.* += 1; // skip '['

    const arr = try ctx.createArray();
    arr.prototype = ctx.array_prototype;

    skipJsonWhitespace(text, pos);

    if (pos.* < text.len and text[pos.*] == ']') {
        pos.* += 1;
        arr.setArrayLength(0);
        return arr.toValue();
    }

    var index: u32 = 0;
    while (pos.* < text.len) {
        // Parse element
        const elem = try parseJsonValueAt(ctx, text, pos, depth + 1);
        try ctx.setIndexChecked(arr, index, elem);
        index += 1;

        skipJsonWhitespace(text, pos);

        // Check for ',' or ']'
        if (pos.* >= text.len) return error.InvalidJson;
        if (text[pos.*] == ']') {
            pos.* += 1;
            arr.setArrayLength(index);
            return arr.toValue();
        }
        if (text[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        return error.InvalidJson;
    }

    return error.InvalidJson;
}

/// Parse JSON object key directly to atom without creating JSString
/// Optimization: avoids string allocation for property keys
fn parseJsonKey(ctx: *context.Context, text: []const u8, pos: *usize) JsonError!object.Atom {
    pos.* += 1; // skip opening '"'
    const start = pos.*;

    // Fast path: scan for closing quote without escapes
    while (pos.* < text.len) {
        const c = text[pos.*];
        if (c == '"') {
            // No escapes - intern directly from JSON text slice
            const key_slice = text[start..pos.*];
            pos.* += 1;
            return ctx.atoms.intern(key_slice) catch return error.OutOfMemory;
        }
        if (c == '\\') {
            // Has escapes - use slow path with temporary buffer
            return parseJsonKeyWithEscapes(ctx, text, pos, start);
        }
        if (c < 0x20) return error.InvalidJson;
        pos.* += 1;
    }

    return error.InvalidJson;
}

/// Slow path for JSON keys with escape sequences
fn parseJsonKeyWithEscapes(ctx: *context.Context, text: []const u8, pos: *usize, start: usize) JsonError!object.Atom {
    // Build unescaped key string
    const ra = ctx.requestAllocator();
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(ra);

    buffer.appendSlice(ra, text[start..pos.*]) catch return error.OutOfMemory;

    while (pos.* < text.len) {
        const c = text[pos.*];
        if (c == '"') {
            pos.* += 1;
            return ctx.atoms.intern(buffer.items) catch return error.OutOfMemory;
        }
        if (c == '\\') {
            pos.* += 1;
            if (pos.* >= text.len) return error.InvalidJson;
            const escaped = text[pos.*];
            pos.* += 1;
            switch (escaped) {
                '"' => buffer.append(ra, '"') catch return error.OutOfMemory,
                '\\' => buffer.append(ra, '\\') catch return error.OutOfMemory,
                '/' => buffer.append(ra, '/') catch return error.OutOfMemory,
                'n' => buffer.append(ra, '\n') catch return error.OutOfMemory,
                'r' => buffer.append(ra, '\r') catch return error.OutOfMemory,
                't' => buffer.append(ra, '\t') catch return error.OutOfMemory,
                'b' => buffer.append(ra, 0x08) catch return error.OutOfMemory,
                'f' => buffer.append(ra, 0x0C) catch return error.OutOfMemory,
                'u' => try appendJsonUnicodeEscape(ra, &buffer, text, pos),
                else => return error.InvalidJson,
            }
        } else {
            if (c < 0x20) return error.InvalidJson;
            buffer.append(ra, c) catch return error.OutOfMemory;
            pos.* += 1;
        }
    }

    return error.InvalidJson;
}

/// Parse JSON string - fast path for strings without escapes
fn parseJsonString(ctx: *context.Context, text: []const u8, pos: *usize) JsonError!value.JSValue {
    pos.* += 1; // skip opening '"'
    const start = pos.*;

    // Fast path: scan for closing quote without escapes
    while (pos.* < text.len) {
        const c = text[pos.*];
        if (c == '"') {
            // No escapes found - create string directly from slice
            const str_slice = text[start..pos.*];
            pos.* += 1;
            return try ctx.createString(str_slice);
        }
        if (c == '\\') {
            // Has escapes - use slow path
            return parseJsonStringWithEscapes(ctx, text, pos, start);
        }
        if (c < 0x20) return error.InvalidJson;
        pos.* += 1;
    }

    return error.InvalidJson;
}

/// Slow path for JSON strings with escape sequences
fn parseJsonStringWithEscapes(ctx: *context.Context, text: []const u8, pos: *usize, start: usize) JsonError!value.JSValue {
    // Copy the part before the first escape
    const ra = ctx.requestAllocator();
    var buffer = std.ArrayList(u8).empty;
    defer buffer.deinit(ra);

    try buffer.appendSlice(ra, text[start..pos.*]);

    while (pos.* < text.len) {
        const c = text[pos.*];
        if (c == '"') {
            pos.* += 1;
            return try ctx.createString(buffer.items);
        }
        if (c == '\\') {
            pos.* += 1;
            if (pos.* >= text.len) return error.InvalidJson;
            const escaped = text[pos.*];
            pos.* += 1;
            switch (escaped) {
                '"' => try buffer.append(ra, '"'),
                '\\' => try buffer.append(ra, '\\'),
                '/' => try buffer.append(ra, '/'),
                'n' => try buffer.append(ra, '\n'),
                'r' => try buffer.append(ra, '\r'),
                't' => try buffer.append(ra, '\t'),
                'b' => try buffer.append(ra, 0x08),
                'f' => try buffer.append(ra, 0x0C),
                'u' => try appendJsonUnicodeEscape(ra, &buffer, text, pos),
                else => return error.InvalidJson,
            }
        } else {
            if (c < 0x20) return error.InvalidJson;
            try buffer.append(ra, c);
            pos.* += 1;
        }
    }

    return error.InvalidJson;
}

fn isJsonHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn readJsonUnicodeEscape(text: []const u8, pos: *usize) JsonError!u16 {
    if (pos.* + 4 > text.len) return error.InvalidJson;
    const hex = text[pos.*..][0..4];
    for (hex) |c| {
        if (!isJsonHexDigit(c)) return error.InvalidJson;
    }
    pos.* += 4;
    return std.fmt.parseInt(u16, hex, 16) catch return error.InvalidJson;
}

fn appendCodepointUtf8(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), codepoint: u21) JsonError!void {
    var encoded: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &encoded) catch return error.InvalidJson;
    try buffer.appendSlice(allocator, encoded[0..len]);
}

fn appendJsonUnicodeEscape(
    allocator: std.mem.Allocator,
    buffer: *std.ArrayList(u8),
    text: []const u8,
    pos: *usize,
) JsonError!void {
    const code = try readJsonUnicodeEscape(text, pos);
    if (code >= 0xD800 and code <= 0xDBFF) {
        if (pos.* + 6 > text.len or text[pos.*] != '\\' or text[pos.* + 1] != 'u') return error.InvalidJson;
        pos.* += 2;
        const low = try readJsonUnicodeEscape(text, pos);
        if (low < 0xDC00 or low > 0xDFFF) return error.InvalidJson;
        const high_part: u21 = @as(u21, code) - 0xD800;
        const low_part: u21 = @as(u21, low) - 0xDC00;
        return appendCodepointUtf8(allocator, buffer, 0x10000 + (high_part << 10) + low_part);
    }
    if (code >= 0xDC00 and code <= 0xDFFF) return error.InvalidJson;
    try appendCodepointUtf8(allocator, buffer, @intCast(code));
}

/// Parse JSON number
fn parseJsonNumber(text: []const u8, pos: *usize) JsonError!value.JSValue {
    const start = pos.*;

    // Optional minus
    const is_negative = pos.* < text.len and text[pos.*] == '-';
    if (pos.* < text.len and text[pos.*] == '-') {
        pos.* += 1;
    }

    // Integer part
    if (pos.* >= text.len) return error.InvalidJson;
    if (pos.* < text.len and text[pos.*] == '0') {
        pos.* += 1;
        if (pos.* < text.len and text[pos.*] >= '0' and text[pos.*] <= '9') return error.InvalidJson;
    } else {
        const digits_start = pos.*;
        while (pos.* < text.len and text[pos.*] >= '0' and text[pos.*] <= '9') {
            pos.* += 1;
        }
        if (pos.* == digits_start) return error.InvalidJson;
    }

    // Fractional part
    var is_float = false;
    if (pos.* < text.len and text[pos.*] == '.') {
        is_float = true;
        pos.* += 1;
        const frac_start = pos.*;
        while (pos.* < text.len and text[pos.*] >= '0' and text[pos.*] <= '9') {
            pos.* += 1;
        }
        if (pos.* == frac_start) return error.InvalidJson;
    }

    // Exponent part
    if (pos.* < text.len and (text[pos.*] == 'e' or text[pos.*] == 'E')) {
        is_float = true;
        pos.* += 1;
        if (pos.* < text.len and (text[pos.*] == '+' or text[pos.*] == '-')) {
            pos.* += 1;
        }
        const exp_start = pos.*;
        while (pos.* < text.len and text[pos.*] >= '0' and text[pos.*] <= '9') {
            pos.* += 1;
        }
        if (pos.* == exp_start) return error.InvalidJson;
    }

    const num_str = text[start..pos.*];

    if (is_float) {
        const f = std.fmt.parseFloat(f64, num_str) catch return error.InvalidJson;
        // JS numbers are all f64; fromFloat is NaN-boxed inline (no allocation)
        // and preserves full precision for fractions and large/exponent values.
        if (f == 0.0 and is_negative) return value.JSValue.fromFloat(-0.0);
        if (f == @trunc(f) and f >= -2147483648 and f <= 2147483647) {
            return value.JSValue.fromInt(@intFromFloat(f));
        }
        return value.JSValue.fromFloat(f);
    } else {
        if (std.mem.eql(u8, num_str, "-0")) return value.JSValue.fromFloat(-0.0);
        const i = std.fmt.parseInt(i32, num_str, 10) catch {
            // Integer overflowed i32; represent as full-precision f64.
            const f = std.fmt.parseFloat(f64, num_str) catch return error.InvalidJson;
            return value.JSValue.fromFloat(f);
        };
        return value.JSValue.fromInt(i);
    }
}

test "JSON.parse number full precision: decimals, large ints, and exponents" {
    const expectEqual = std.testing.expectEqual;

    // Decimal must keep its fractional part (was truncated to 9).
    {
        var pos: usize = 0;
        const v = try parseJsonNumber("9.99", &pos);
        try expectEqual(@as(?f64, 9.99), v.toNumber());
    }

    // Integer larger than 2^31 must not overflow i32 / panic.
    {
        var pos: usize = 0;
        const v = try parseJsonNumber("3000000000", &pos);
        try expectEqual(@as(?f64, 3000000000.0), v.toNumber());
    }

    // Millisecond-scale timestamp (~1.7e12) must round-trip exactly.
    {
        var pos: usize = 0;
        const v = try parseJsonNumber("1700000000000", &pos);
        try expectEqual(@as(?f64, 1700000000000.0), v.toNumber());
    }

    // Exponent literal that is an integer value still parses correctly.
    {
        var pos: usize = 0;
        const v = try parseJsonNumber("1.5e3", &pos);
        try expectEqual(@as(?f64, 1500.0), v.toNumber());
    }

    // Large exponent literal beyond i32 range must use full-precision f64.
    {
        var pos: usize = 0;
        const v = try parseJsonNumber("1.7e12", &pos);
        try expectEqual(@as(?f64, 1.7e12), v.toNumber());
    }
}

test "JSON.parse is strict and preserves negative zero" {
    const allocator = std.testing.allocator;
    const gc_mod = @import("../gc.zig");
    const heap_mod = @import("../heap.zig");

    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var heap_state = heap_mod.Heap.init(allocator, .{});
    defer heap_state.deinit();
    gc_state.setHeap(&heap_state);

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "true false"));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "1."));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "1e"));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "01"));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"bad\\v\""));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"bad\x01\""));

    const neg_zero = try parseJsonValue(ctx, "-0");
    try std.testing.expectEqual(value.JSValue.fromFloat(-0.0).raw, neg_zero.raw);

    const neg_zero_exp = try parseJsonValue(ctx, "-0e0");
    try std.testing.expectEqual(value.JSValue.fromFloat(-0.0).raw, neg_zero_exp.raw);
}

test "JSON.parse object duplicate keys use the last value" {
    const allocator = std.testing.allocator;
    const gc_mod = @import("../gc.zig");
    const heap_mod = @import("../heap.zig");

    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var heap_state = heap_mod.Heap.init(allocator, .{});
    defer heap_state.deinit();
    gc_state.setHeap(&heap_state);

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const parsed = try parseJsonValue(ctx, "{\"a\":1,\"a\":2}");
    try std.testing.expect(parsed.isObject());
    const obj = parsed.toPtr(object.JSObject);
    defer obj.destroy(allocator);

    const atom = try ctx.atoms.intern("a");
    const stored = obj.getProperty(ctx.hidden_class_pool.?, atom) orelse return error.MissingParsedProperty;
    try std.testing.expectEqual(@as(i32, 2), stored.getInt());
}

test "JSON shape cache stays bound to each hidden class pool" {
    const allocator = std.testing.allocator;
    const gc_mod = @import("../gc.zig");
    const heap_mod = @import("../heap.zig");

    var gc_a = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_a.deinit();
    var heap_a = heap_mod.Heap.init(allocator, .{});
    defer heap_a.deinit();
    gc_a.setHeap(&heap_a);
    const ctx_a = try context.Context.init(allocator, &gc_a, .{});
    defer ctx_a.deinit();

    const atom_a_a = try ctx_a.atoms.intern("a");
    const atom_b_a = try ctx_a.atoms.intern("b");
    const pool_a = ctx_a.hidden_class_pool.?;
    var reversed_class = try pool_a.addProperty(pool_a.getEmptyClass(), atom_b_a);
    reversed_class = try pool_a.addProperty(reversed_class, atom_a_a);

    {
        var gc_b = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
        defer gc_b.deinit();
        var heap_b = heap_mod.Heap.init(allocator, .{});
        defer heap_b.deinit();
        gc_b.setHeap(&heap_b);
        const ctx_b = try context.Context.init(allocator, &gc_b, .{});
        defer ctx_b.deinit();

        const atom_a_b = try ctx_b.atoms.intern("a");
        const atom_b_b = try ctx_b.atoms.intern("b");
        try std.testing.expectEqual(atom_a_a, atom_a_b);
        try std.testing.expectEqual(atom_b_a, atom_b_b);

        const parsed_b = try parseJsonValue(ctx_b, "{\"a\":1,\"b\":2}");
        const object_b = parsed_b.toPtr(object.JSObject);
        defer object_b.destroy(allocator);
        try std.testing.expectEqual(@as(i32, 1), object_b.getProperty(ctx_b.hidden_class_pool.?, atom_a_b).?.getInt());
        try std.testing.expectEqual(@as(i32, 2), object_b.getProperty(ctx_b.hidden_class_pool.?, atom_b_b).?.getInt());

        const reversed_b = try parseJsonValue(ctx_b, "{\"b\":3,\"a\":4}");
        const reversed_object_b = reversed_b.toPtr(object.JSObject);
        defer reversed_object_b.destroy(allocator);
        try std.testing.expectEqual(@as(i32, 4), reversed_object_b.getProperty(ctx_b.hidden_class_pool.?, atom_a_b).?.getInt());
        try std.testing.expectEqual(@as(i32, 3), reversed_object_b.getProperty(ctx_b.hidden_class_pool.?, atom_b_b).?.getInt());

        const parsed_b_again = try parseJsonValue(ctx_b, "{\"a\":5,\"b\":6}");
        const object_b_again = parsed_b_again.toPtr(object.JSObject);
        defer object_b_again.destroy(allocator);
        try std.testing.expectEqual(object_b.hidden_class_idx, object_b_again.hidden_class_idx);
    }

    const parsed_a = try parseJsonValue(ctx_a, "{\"a\":1,\"b\":2}");
    const object_a = parsed_a.toPtr(object.JSObject);
    defer object_a.destroy(allocator);
    try std.testing.expectEqual(@as(i32, 1), object_a.getProperty(ctx_a.hidden_class_pool.?, atom_a_a).?.getInt());
    try std.testing.expectEqual(@as(i32, 2), object_a.getProperty(ctx_a.hidden_class_pool.?, atom_b_a).?.getInt());

    const reversed_a = try parseJsonValue(ctx_a, "{\"b\":3,\"a\":4}");
    const reversed_object_a = reversed_a.toPtr(object.JSObject);
    defer reversed_object_a.destroy(allocator);
    try std.testing.expectEqual(@as(i32, 4), reversed_object_a.getProperty(ctx_a.hidden_class_pool.?, atom_a_a).?.getInt());
    try std.testing.expectEqual(@as(i32, 3), reversed_object_a.getProperty(ctx_a.hidden_class_pool.?, atom_b_a).?.getInt());
}

test "JSON.parse unicode escapes combine surrogate pairs and reject lone surrogates" {
    const allocator = std.testing.allocator;
    const gc_mod = @import("../gc.zig");
    const heap_mod = @import("../heap.zig");

    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var heap_state = heap_mod.Heap.init(allocator, .{});
    defer heap_state.deinit();
    gc_state.setHeap(&heap_state);

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const grin = try parseJsonValue(ctx, "\"\\uD83D\\uDE00\"");
    defer string.freeString(allocator, grin.toPtr(string.JSString));
    try std.testing.expectEqualStrings("\xF0\x9F\x98\x80", getStringDataCtx(grin, ctx).?);

    const keyed = try parseJsonValue(ctx, "{\"\\uD83D\\uDE00\":1}");
    const key_obj = keyed.toPtr(object.JSObject);
    defer key_obj.destroy(allocator);

    const key_atom = try ctx.atoms.intern("\xF0\x9F\x98\x80");
    try std.testing.expectEqual(@as(i32, 1), key_obj.getProperty(ctx.hidden_class_pool.?, key_atom).?.getInt());

    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"\\uD83D\""));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"\\uDE00\""));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "{\"a\":1,"));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"\\u+041\""));
    try std.testing.expectError(error.InvalidJson, parseJsonValue(ctx, "\"\\u0_41\""));
}

test "JSON.parse returns null_val for JSON null" {
    const allocator = std.testing.allocator;
    const gc_mod = @import("../gc.zig");
    const heap_mod = @import("../heap.zig");

    var gc_state = try gc_mod.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var heap_state = heap_mod.Heap.init(allocator, .{});
    defer heap_state.deinit();
    gc_state.setHeap(&heap_state);

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const parsed = try parseJsonValue(ctx, "null");
    try std.testing.expect(parsed.isNull());
}
