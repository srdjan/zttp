//! Type Pool: Structured type representation for the Sound Edition type system.
//!
//! Types are stored in a flat, indexed pool for cache-friendly access. Complex types
//! (records, functions, unions) store children via (start, count) pairs into separate
//! field/param/member arrays.
//!
//! Includes:
//! - Recursive descent parser for type expression strings
//! - Structural subtyping via isAssignableTo
//! - Display formatting for diagnostics

const std = @import("std");
const parseTypeText = @import("type_syntax_lowering.zig").parseTypeText;
const type_key = @import("type_key.zig");

// ---------------------------------------------------------------------------
// Type indices
// ---------------------------------------------------------------------------

/// Index into the TypePool node array.
pub const TypeIndex = u16;

/// Sentinel for semantic absence: no annotation, unresolved inference, or an
/// invalid type expression. Operational failures are recorded separately on
/// `TypePool` and must be checked with `ensureHealthy` before consuming types.
pub const null_type_idx: TypeIndex = std.math.maxInt(TypeIndex);

/// A poisoned pool cannot safely support type or proof decisions. The first
/// failure is sticky because compound constructors may already have appended
/// partial backing storage by the time the failure becomes observable.
pub const TypePoolError = error{
    TypePoolCapacityExceeded,
} || std.mem.Allocator.Error;

pub const NameRef = struct {
    start: u16,
    len: u8,
};

// ---------------------------------------------------------------------------
// Type tags
// ---------------------------------------------------------------------------

pub const TypeTag = enum(u8) {
    // Primitives
    t_boolean,
    t_number,
    t_string,
    t_null,
    /// `Dict<K, V>` (spec 6.2): key type in `data.a`, value type in `data.b`.
    t_dict,
    /// `Bytes` (spec 6.3). A primitive, not a constructor: it takes no type
    /// parameters and holds no member type, so it needs no payload and cannot
    /// carry a cycle.
    t_bytes,
    t_undefined,
    t_void,
    t_never,
    t_unknown_type, // TypeScript 'unknown' type

    // Compound
    t_record, // { field: Type; ... }
    t_array, // T[]
    t_tuple, // [T, U]
    t_function, // (params) => ReturnType
    t_union, // T | U | V
    t_intersection, // T & U & V

    // Literals
    t_literal_string, // "GET", "POST"
    t_literal_number, // 200, 404
    t_literal_bool, // true, false

    // References
    t_ref, // named type reference (Foo, Bar)
    t_generic_param, // type variable (T in <T>)
    t_generic_app, // generic application (Result<T>)

    // Template literal type
    t_template_literal, // `/api/${string}` (pattern of literal + type slot parts)

    // Optional shorthand
    t_nullable, // T | undefined (wraps inner type)

    /// The type of an expression whose operator the checker already refused.
    /// One mistake gets one message: assignability accepts it silently, so the
    /// refused expression does not raise a second diagnostic where its value is
    /// used. It is not a pool failure (`TypePool.failure`) and not the absence
    /// sentinel (`null_type_idx`), and it never leaves the type checker: every
    /// getter another checker reads maps it to `null_type_idx`. Appended last
    /// so the tags above keep their numbers.
    t_error,
};

// ---------------------------------------------------------------------------
// Type data payloads
// ---------------------------------------------------------------------------

/// Record (object) type field.
pub const RecordField = struct {
    /// Name of the field (stored as byte offset/len into name pool, or atom index).
    name_start: u16,
    name_len: u8,
    type_idx: TypeIndex,
    optional: bool,
    readonly: bool = false,
};

/// Function parameter.
pub const FuncParam = struct {
    name_start: u16,
    name_len: u8,
    type_idx: TypeIndex,
    optional: bool,
};

/// Template literal type part: either a literal string segment or a type slot.
pub const TemplatePart = struct {
    kind: enum(u1) { literal, type_slot },
    /// For literal: name_start/name_len in name pool. For type_slot: type_idx.
    name_start: u16 = 0,
    name_len: u8 = 0,
    type_idx: TypeIndex = null_type_idx,
};

/// Packed payload for a TypeNode, interpreted based on the tag.
pub const TypeData = packed struct(u32) {
    a: u16 = 0, // meaning depends on tag
    b: u16 = 0, // meaning depends on tag
};

pub const NominalOrigin = struct {
    module_path: []const u8,
    declaration_start: u32,
};

pub const NominalConstruction = enum {
    legacy_implicit,
    explicit_only,
    /// A runtime object that only named operations read. Unlike any other
    /// nominal, it is not assignable to its base type.
    opaque_value,
};

/// A single type in the pool.
pub const TypeNode = struct {
    tag: TypeTag,
    data: TypeData,
    /// For nominal types (capability interfaces), prevents structural forgery.
    nominal: bool = false,
    /// Set on a `t_tuple` written `readonly [T, U]`. A tuple has no spare
    /// payload word for the flag, as `t_array` has in `data.b`.
    readonly_tuple: bool = false,
    /// The declared name of a `distinct type`. A nominal node copies its base
    /// node's tag and data, so without the name two distinct types over the
    /// same base differ only by pool index - and a canonical key computed from
    /// tag and data alone would report them as one type.
    nominal_name: NameRef = .{ .start = 0, .len = 0 },
    nominal_module: NameRef = .{ .start = 0, .len = 0 },
    nominal_declaration_start: u32 = 0,
    nominal_construction: NominalConstruction = .legacy_implicit,
};

// ---------------------------------------------------------------------------
// Type Pool
// ---------------------------------------------------------------------------

pub const TypePool = struct {
    nodes: std.ArrayListUnmanaged(TypeNode),
    fields: std.ArrayListUnmanaged(RecordField),
    params: std.ArrayListUnmanaged(FuncParam),
    /// Union members, tuple elements, generic type args
    members: std.ArrayListUnmanaged(TypeIndex),
    /// Name storage for record fields and function params
    names: std.ArrayListUnmanaged(u8),
    /// Template literal type parts storage
    template_parts: std.ArrayListUnmanaged(TemplatePart),
    /// Canonical type keys (`type_key.zig`): the pool's structural identity
    /// function, computed on demand and owned until `deinit`.
    key_memo: std.AutoHashMapUnmanaged(TypeIndex, []const u8),
    /// Literal-type nodes by value, so equal literals share one node.
    literal_memo: std.AutoHashMapUnmanaged(u64, TypeIndex) = .empty,
    /// The record types the checker itself builds for a fallible export's
    /// `Result`. Membership is by type index, set where the record is created,
    /// never by shape: a record a handler declares never enters this set.
    result_records: std.AutoHashMapUnmanaged(TypeIndex, void) = .empty,
    /// Records inferred by narrowing an `unknown` value with a record pattern.
    /// Their declared fields stay precise. Any other field reads as `unknown`.
    /// Source record declarations never enter this set.
    unknown_field_records: std.AutoHashMapUnmanaged(TypeIndex, void) = .empty,
    /// The recursive types that came from another module and that no import
    /// names. See `addRecursiveType`.
    recursive_types: std.ArrayListUnmanaged(RecursiveType) = .empty,
    /// Operational failure is separate from `null_type_idx`, which remains a
    /// semantic absence sentinel. Once poisoned, the pool must be discarded.
    failure: ?TypePoolError = null,

    // Pre-allocated primitive indices (populated during init)
    idx_boolean: TypeIndex = null_type_idx,
    idx_number: TypeIndex = null_type_idx,
    idx_string: TypeIndex = null_type_idx,
    /// `Bytes` gets a pool slot beside `idx_string` rather than a constructor
    /// like `Dict`: it has no parameters, so every occurrence is the same type.
    idx_bytes: TypeIndex = null_type_idx,
    idx_null: TypeIndex = null_type_idx,
    idx_undefined: TypeIndex = null_type_idx,
    idx_void: TypeIndex = null_type_idx,
    idx_never: TypeIndex = null_type_idx,
    idx_unknown: TypeIndex = null_type_idx,
    /// The refused-expression type (`TypeTag.t_error`). Created with the pool
    /// so asking for it cannot fail.
    idx_error: TypeIndex = null_type_idx,
    /// The `.value` of `requestJson` and `parseJson`. It is a second
    /// `t_unknown_type` node, so every rule that reads the tag treats it as
    /// `unknown`: a guard narrows it, it flows where `unknown` flows. Only the
    /// checker's read refusal tells the two apart, by this index, because at
    /// run time the value is a Dict and a member or index read is undefined.
    /// It is created after `idx_error`, so every earlier index is unchanged.
    idx_json_value: TypeIndex = null_type_idx,

    pub fn init(allocator: std.mem.Allocator) TypePool {
        var pool = TypePool{
            .nodes = .empty,
            .fields = .empty,
            .params = .empty,
            .members = .empty,
            .names = .empty,
            .template_parts = .empty,
            .key_memo = .empty,
        };
        // Pre-allocate primitive types
        pool.idx_boolean = pool.addNode(allocator, .{ .tag = .t_boolean, .data = .{} });
        pool.idx_number = pool.addNode(allocator, .{ .tag = .t_number, .data = .{} });
        pool.idx_string = pool.addNode(allocator, .{ .tag = .t_string, .data = .{} });
        pool.idx_bytes = pool.addNode(allocator, .{ .tag = .t_bytes, .data = .{} });
        pool.idx_null = pool.addNode(allocator, .{ .tag = .t_null, .data = .{} });
        pool.idx_undefined = pool.addNode(allocator, .{ .tag = .t_undefined, .data = .{} });
        pool.idx_void = pool.addNode(allocator, .{ .tag = .t_void, .data = .{} });
        pool.idx_never = pool.addNode(allocator, .{ .tag = .t_never, .data = .{} });
        pool.idx_unknown = pool.addNode(allocator, .{ .tag = .t_unknown_type, .data = .{} });
        pool.idx_error = pool.addNode(allocator, .{ .tag = .t_error, .data = .{} });
        pool.idx_json_value = pool.addNode(allocator, .{ .tag = .t_unknown_type, .data = .{} });
        return pool;
    }

    pub fn deinit(self: *TypePool, allocator: std.mem.Allocator) void {
        self.nodes.deinit(allocator);
        self.fields.deinit(allocator);
        self.params.deinit(allocator);
        self.members.deinit(allocator);
        self.names.deinit(allocator);
        self.template_parts.deinit(allocator);
        var keys = self.key_memo.valueIterator();
        while (keys.next()) |key| allocator.free(key.*);
        self.key_memo.deinit(allocator);
        self.literal_memo.deinit(allocator);
        self.result_records.deinit(allocator);
        self.unknown_field_records.deinit(allocator);
        self.recursive_types.deinit(allocator);
    }

    /// Mark `idx` as a Result record that the checker built. The returned
    /// index is `idx`, so a creator writes `pool.markResultRecord(a, pool.addRecord(...))`.
    pub fn markResultRecord(self: *TypePool, allocator: std.mem.Allocator, idx: TypeIndex) TypeIndex {
        if (idx == null_type_idx) return idx;
        self.result_records.put(allocator, idx, {}) catch self.recordFailure(error.OutOfMemory);
        return idx;
    }

    pub fn isResultRecord(self: *const TypePool, idx: TypeIndex) bool {
        return self.result_records.contains(idx);
    }

    /// Mark one inferred record as retaining unknown fields from its source.
    pub fn markUnknownFieldRecord(self: *TypePool, allocator: std.mem.Allocator, idx: TypeIndex) TypeIndex {
        if (idx == null_type_idx) return idx;
        if (self.key_memo.fetchRemove(idx)) |entry| allocator.free(entry.value);
        self.unknown_field_records.put(allocator, idx, {}) catch self.recordFailure(error.OutOfMemory);
        return idx;
    }

    /// Whether the source can have fields the record does not declare.
    pub fn hasUnknownFields(self: *const TypePool, idx: TypeIndex) bool {
        return self.unknown_field_records.contains(idx);
    }

    /// Preserve unknown fields when a derived record copies a source record.
    pub fn copyUnknownFieldMetadata(self: *TypePool, allocator: std.mem.Allocator, source: TypeIndex, target: TypeIndex) TypeIndex {
        if (!self.hasUnknownFields(source)) return target;
        return self.markUnknownFieldRecord(allocator, target);
    }

    /// The marked Result record `{ ok: boolean; value?: V; error?: E; errors?: S }`.
    /// The field order is the one every Result consumer reads. A failure can
    /// sit under `errors` instead of `error`, so when `errors_type` is not
    /// `never` the `error` field also admits `undefined`.
    pub fn addTypedResult(
        self: *TypePool,
        allocator: std.mem.Allocator,
        value_type: TypeIndex,
        error_type: TypeIndex,
        errors_type: TypeIndex,
    ) TypeIndex {
        const ok_n = self.addName(allocator, "ok");
        const val_n = self.addName(allocator, "value");
        const err_n = self.addName(allocator, "error");
        const errs_n = self.addName(allocator, "errors");
        const declared_error = if (errors_type == self.idx_never) error_type else self.withUndefined(allocator, error_type);
        return self.markResultRecord(allocator, self.addRecord(allocator, &.{
            .{ .name_start = ok_n.start, .name_len = ok_n.len, .type_idx = self.idx_boolean, .optional = false },
            .{ .name_start = val_n.start, .name_len = val_n.len, .type_idx = value_type, .optional = true },
            .{ .name_start = err_n.start, .name_len = err_n.len, .type_idx = declared_error, .optional = true },
            .{ .name_start = errs_n.start, .name_len = errs_n.len, .type_idx = errors_type, .optional = true },
        }));
    }

    /// `type_idx` with `undefined` added. `unknown`, `undefined`, an optional
    /// type, and a union that has `undefined` or `unknown` already admit it.
    pub fn withUndefined(self: *TypePool, allocator: std.mem.Allocator, type_idx: TypeIndex) TypeIndex {
        if (type_idx == null_type_idx) return type_idx;
        if (type_idx == self.idx_never) return self.idx_undefined;
        const tag = self.getTag(type_idx) orelse return type_idx;
        switch (tag) {
            .t_unknown_type, .t_undefined, .t_nullable => return type_idx,
            .t_union => {
                for (self.getUnionMembers(type_idx)) |member| {
                    const member_tag = self.getTag(member) orelse continue;
                    if (member_tag == .t_undefined or member_tag == .t_unknown_type) return type_idx;
                }
            },
            // exhaustive: any other type does not admit `undefined`, so it is added below.
            else => {},
        }
        return self.addUnion(allocator, &.{ type_idx, self.idx_undefined });
    }

    // -------------------------------------------------------------------
    // Canonical key memo (see type_key.zig)
    // -------------------------------------------------------------------

    /// The memoized canonical key for `idx`, or null if it has not been
    /// computed. `type_key.typeKey` is the only intended caller.
    pub fn lookupTypeKey(self: *const TypePool, idx: TypeIndex) ?[]const u8 {
        return self.key_memo.get(idx);
    }

    /// Store `key` for `idx` and return the pool-owned copy, which stays valid
    /// until `deinit`. Each key is its own allocation rather than a slice into
    /// a shared arena: a growing arena reallocates, and every key handed out
    /// before that point would dangle.
    pub fn storeTypeKey(
        self: *TypePool,
        allocator: std.mem.Allocator,
        idx: TypeIndex,
        key: []const u8,
    ) std.mem.Allocator.Error![]const u8 {
        const owned = try allocator.dupe(u8, key);
        errdefer allocator.free(owned);
        try self.key_memo.put(allocator, idx, owned);
        return owned;
    }

    /// True when `idx`, or any type it is built from, is the refused-expression
    /// type. The walk is depth-bounded, and running out of depth answers true:
    /// a caller uses this to keep the error type from escaping, so a doubtful
    /// answer must be the one that hides the type.
    pub fn mentionsError(self: *const TypePool, idx: TypeIndex) bool {
        return self.mentionsErrorAt(idx, 0);
    }

    fn mentionsErrorAt(self: *const TypePool, idx: TypeIndex, depth: u8) bool {
        if (idx == null_type_idx) return false;
        if (idx == self.idx_error) return true;
        if (depth >= 12) return true;
        const tag = self.getTag(idx) orelse return false;
        const next = depth + 1;
        switch (tag) {
            .t_error => return true,
            .t_union => for (self.getUnionMembers(idx)) |member| {
                if (self.mentionsErrorAt(member, next)) return true;
            },
            .t_intersection => for (self.getIntersectionMembers(idx)) |member| {
                if (self.mentionsErrorAt(member, next)) return true;
            },
            .t_tuple => for (self.getTupleElements(idx)) |member| {
                if (self.mentionsErrorAt(member, next)) return true;
            },
            .t_record => for (self.getRecordFields(idx)) |field| {
                if (self.mentionsErrorAt(field.type_idx, next)) return true;
            },
            .t_array => return self.mentionsErrorAt(self.getArrayElement(idx), next),
            .t_nullable => return self.mentionsErrorAt(self.getNullableInner(idx), next),
            .t_dict => return self.mentionsErrorAt(self.getDictKey(idx), next) or
                self.mentionsErrorAt(self.getDictValue(idx), next),
            .t_function => {
                const info = self.getFunctionInfo(idx);
                if (self.mentionsErrorAt(info.ret, next)) return true;
                for (info.params) |param| {
                    if (self.mentionsErrorAt(param.type_idx, next)) return true;
                }
            },
            .t_generic_app => {
                const info = self.getGenericAppInfo(idx);
                if (self.mentionsErrorAt(info.base, next)) return true;
                for (info.args) |arg| {
                    if (self.mentionsErrorAt(arg, next)) return true;
                }
            },
            .t_boolean,
            .t_number,
            .t_string,
            .t_null,
            .t_bytes,
            .t_undefined,
            .t_void,
            .t_never,
            .t_unknown_type,
            .t_literal_string,
            .t_literal_number,
            .t_literal_bool,
            .t_ref,
            .t_generic_param,
            .t_template_literal,
            => {},
        }
        return false;
    }

    /// Reject any type/proof result produced after the pool failed to allocate
    /// or outgrew its compact representation.
    pub fn ensureHealthy(self: *const TypePool) TypePoolError!void {
        if (self.failure) |failure| return failure;
    }

    fn recordFailure(self: *TypePool, failure: TypePoolError) void {
        if (self.failure == null) self.failure = failure;
    }

    fn isPoisoned(self: *const TypePool) bool {
        return self.failure != null;
    }

    fn failIndex(self: *TypePool, failure: TypePoolError) TypeIndex {
        self.recordFailure(failure);
        return null_type_idx;
    }

    fn failName(self: *TypePool, failure: TypePoolError) NameRef {
        self.recordFailure(failure);
        return .{ .start = 0, .len = 0 };
    }

    // -------------------------------------------------------------------
    // Node creation
    // -------------------------------------------------------------------

    fn addNode(self: *TypePool, allocator: std.mem.Allocator, node: TypeNode) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        // TypeIndex is u16 and null_type_idx == maxInt(u16). Fail closed before
        // the cast can either truncate (silent wrong-node aliasing in ReleaseFast)
        // or produce an index that collides with null_type_idx. This guards every
        // producer below, since they all route through addNode.
        if (self.nodes.items.len >= std.math.maxInt(u16)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        const idx: TypeIndex = @intCast(self.nodes.items.len);
        self.nodes.append(allocator, node) catch return self.failIndex(error.OutOfMemory);
        return idx;
    }

    fn fitsU16(value: usize) bool {
        return value <= std.math.maxInt(u16);
    }

    fn fitsU16Range(start: usize, count: usize) bool {
        return fitsU16(start) and fitsU16(count) and count <= std.math.maxInt(usize) - start;
    }

    fn fitsPackedFunction(start: usize, count: usize) bool {
        return start <= 0x0FFF and count <= 15;
    }

    /// Store a name string and return (start, len).
    pub fn addName(self: *TypePool, allocator: std.mem.Allocator, name: []const u8) NameRef {
        if (self.isPoisoned()) return .{ .start = 0, .len = 0 };
        // The names arena offset is stored as u16; once it exceeds u16 range a
        // further @intCast would truncate (mis-identifying a field/param/ref name
        // -> unsound compares) or panic. Fail closed with an empty (unknown) name.
        if (self.names.items.len > std.math.maxInt(u16)) {
            return self.failName(error.TypePoolCapacityExceeded);
        }
        // A longer name must not be cut to 255 bytes: two names that differ only
        // after byte 255 would store identically and compare equal. Fail closed.
        if (name.len > std.math.maxInt(u8)) return self.failName(error.TypePoolCapacityExceeded);
        const start: u16 = @intCast(self.names.items.len);
        const len: u8 = @intCast(name.len);
        self.names.appendSlice(allocator, name) catch return self.failName(error.OutOfMemory);
        return .{ .start = start, .len = len };
    }

    /// Get a name string by (start, len).
    pub fn getName(self: *const TypePool, start: u16, len: u8) []const u8 {
        // Widen before adding: `start` (u16) + `len` (u8) peer-resolves to u16
        // and would overflow-panic for a name stored near the 64KB mark before
        // the bounds guard could run. The guard must fail closed, not crash.
        const end: usize = @as(usize, start) + @as(usize, len);
        if (end > self.names.items.len) return "";
        return self.names.items[start..end];
    }

    /// Get the tag for a type index.
    pub fn getTag(self: *const TypePool, idx: TypeIndex) ?TypeTag {
        if (idx == null_type_idx or idx >= self.nodes.items.len) return null;
        return self.nodes.items[idx].tag;
    }

    /// Widen a literal type to its base type. Returns the index unchanged
    /// for non-literal types. Used to prevent let bindings from being locked
    /// to a specific literal value.
    pub fn widenLiteral(self: *const TypePool, idx: TypeIndex) TypeIndex {
        const tag = self.getTag(idx) orelse return idx;
        return switch (tag) {
            .t_literal_string => self.idx_string,
            .t_literal_number => self.idx_number,
            .t_literal_bool => self.idx_boolean,
            else => idx,
        };
    }

    /// Get the data for a type index.
    pub fn getData(self: *const TypePool, idx: TypeIndex) ?TypeData {
        if (idx == null_type_idx or idx >= self.nodes.items.len) return null;
        return self.nodes.items[idx].data;
    }

    /// Check if a type is nominal.
    pub fn isNominal(self: *const TypePool, idx: TypeIndex) bool {
        if (idx == null_type_idx or idx >= self.nodes.items.len) return false;
        return self.nodes.items[idx].nominal;
    }

    /// Create a nominal (branded) alias of a base type. The resulting type is
    /// structurally identical but incompatible with other types via nominal flag.
    /// Returns the new nominal type index.
    pub fn addNominalAlias(self: *TypePool, allocator: std.mem.Allocator, base: TypeIndex, name: []const u8) TypeIndex {
        return self.addNominalAliasWithOrigin(allocator, base, name, .{
            .module_path = "",
            .declaration_start = 0,
        }, .legacy_implicit);
    }

    pub fn addNominalAliasWithOrigin(
        self: *TypePool,
        allocator: std.mem.Allocator,
        base: TypeIndex,
        name: []const u8,
        origin: NominalOrigin,
        construction: NominalConstruction,
    ) TypeIndex {
        const base_node = if (base < self.nodes.items.len) self.nodes.items[base] else return null_type_idx;
        const n = self.addName(allocator, name);
        const module = self.addName(allocator, origin.module_path);
        return self.addNode(allocator, .{
            .tag = base_node.tag,
            .data = base_node.data,
            .nominal = true,
            .nominal_name = n,
            .nominal_module = module,
            .nominal_declaration_start = origin.declaration_start,
            .nominal_construction = construction,
        });
    }

    /// The declared name of a `distinct type`, or the empty string for a
    /// non-nominal node. Two nominal nodes with different names are different
    /// types even when their tag and data agree.
    pub fn nominalName(self: *const TypePool, idx: TypeIndex) []const u8 {
        if (idx == null_type_idx or idx >= self.nodes.items.len) return "";
        const node = self.nodes.items[idx];
        if (!node.nominal) return "";
        return self.getName(node.nominal_name.start, node.nominal_name.len);
    }

    pub fn nominalOrigin(self: *const TypePool, idx: TypeIndex) ?NominalOrigin {
        if (!self.isNominal(idx)) return null;
        const node = self.nodes.items[idx];
        return .{
            .module_path = self.getName(node.nominal_module.start, node.nominal_module.len),
            .declaration_start = node.nominal_declaration_start,
        };
    }

    pub fn nominalConstruction(self: *const TypePool, idx: TypeIndex) ?NominalConstruction {
        if (!self.isNominal(idx)) return null;
        return self.nodes.items[idx].nominal_construction;
    }

    fn sameNominalOrigin(self: *const TypePool, first: TypeIndex, second: TypeIndex) bool {
        const a = self.nominalOrigin(first) orelse return false;
        const b = self.nominalOrigin(second) orelse return false;
        if (a.module_path.len == 0 and b.module_path.len == 0) {
            const name = self.nominalName(first);
            return name.len > 0 and std.mem.eql(u8, name, self.nominalName(second));
        }
        if (a.module_path.len == 0 or b.module_path.len == 0) return false;
        return a.declaration_start == b.declaration_start and
            std.mem.eql(u8, a.module_path, b.module_path);
    }

    /// Unwrap a nominal type to its base primitive. A non-nominal type, and a
    /// nominal one over a base this does not name, come back unchanged.
    ///
    /// The base is recovered from the tag rather than stored. `addNominalAlias`
    /// copies the base node's tag and data and keeps no pointer back to it, so
    /// the tag is the only record of what was branded. That is exact while a
    /// nominal base is a scalar, which ZTS048 enforces at the declaration.
    ///
    /// This must not delegate to `widenLiteral`, which answers wrongly for
    /// every nominal that exists: a brand over `string` carries `.t_string`,
    /// not `.t_literal_string`, so it falls through the literal arms and the
    /// function returns its own argument. The one caller keys on the tag,
    /// which is the same either way, so a wrong answer there goes unnoticed.
    pub fn unwrapNominal(self: *const TypePool, idx: TypeIndex) TypeIndex {
        if (!self.isNominal(idx)) return idx;
        return switch (self.getTag(idx) orelse return idx) {
            .t_string => self.idx_string,
            .t_number => self.idx_number,
            .t_boolean => self.idx_boolean,
            else => idx,
        };
    }

    // -------------------------------------------------------------------
    // Compound type constructors
    // -------------------------------------------------------------------

    /// Create a record type with the given fields.
    pub fn addRecord(self: *TypePool, allocator: std.mem.Allocator, record_fields: []const RecordField) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const start = self.fields.items.len;
        if (!fitsU16Range(start, record_fields.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.fields.appendSlice(allocator, record_fields) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_record,
            .data = .{ .a = @intCast(start), .b = @intCast(record_fields.len) },
        });
    }

    fn flattenUnionInto(
        self: *const TypePool,
        allocator: std.mem.Allocator,
        union_members: []const TypeIndex,
        out: *std.ArrayListUnmanaged(TypeIndex),
        depth: u8,
    ) std.mem.Allocator.Error!void {
        if (depth > 16) return;
        for (union_members) |member| {
            if (self.getTag(member) == .t_union) {
                try self.flattenUnionInto(allocator, self.getUnionMembers(member), out, depth + 1);
                continue;
            }
            try out.append(allocator, member);
        }
    }

    /// Whether one union member subsumes another, for the purpose of dropping
    /// the narrower one. Three members are never dropped, and each exclusion is
    /// a case where assignability is not the question being asked.
    ///
    /// An **intersection** is a value shape plus obligations, and it is
    /// assignable to any of its own members. `Effects<string, "env">` resolves
    /// to `string & { __zttp_effect__: ... }`, so in
    /// `Effects<string, "env"> | string` the marker branch is assignable to the
    /// plain one - and dropping it deletes a declared capability ceiling,
    /// leaving a type that reads as though the author declared nothing.
    ///
    /// A **nominal** member carries a brand that its base does not, which is
    /// the whole point of a `distinct type`.
    ///
    /// An **unresolved name** still answers true in either direction while D1
    /// amendment A1 is deferred, so `string | SomeAlias` would collapse to
    /// whichever member happened to be compared second.
    ///
    /// A **structural** member - record, array, tuple, or function - is never
    /// dropped either, and for the same reason as the intersection. Between two
    /// records assignability is width subtyping, so the *wider* record is the
    /// assignable one: in `{ id: string } | { id: string; error: string }` the
    /// second member is assignable to the first, and dropping it deletes the
    /// error variant from the declared type. `zts check --json` then publishes
    /// one object schema instead of two, and `r.error` on a value the author
    /// declared reports "property does not exist" on a correct program. Arrays,
    /// tuples, and functions carry the same variance and lose the same way.
    /// What subsumption is for is a member that adds nothing - a literal
    /// beside its own base type - and that still collapses.
    fn unionMemberSubsumes(self: *const TypePool, wider: TypeIndex, narrower: TypeIndex) bool {
        if (!self.canBeSubsumed(narrower)) return false;
        if (self.firstUnresolvedName(wider) != null) return false;
        if (self.firstUnresolvedName(narrower) != null) return false;
        return self.isAssignableTo(narrower, wider);
    }

    fn canBeSubsumed(self: *const TypePool, idx: TypeIndex) bool {
        return self.getTag(idx) != .t_intersection and !self.isStructural(idx) and !self.isNominal(idx);
    }

    /// A type whose assignability to another of its kind is width or variance
    /// subtyping rather than "describes no additional value".
    fn isStructural(self: *const TypePool, idx: TypeIndex) bool {
        const tag = self.getTag(idx) orelse return false;
        return switch (tag) {
            .t_record, .t_array, .t_tuple, .t_function => true,
            // exhaustive: every other tag is a scalar, a literal, `unknown`, or
            // a composite the caller already excluded, and for those
            // assignability answers the question the join is asking.
            else => false,
        };
    }

    /// Create a union type from members, normalized per D1 section 3.
    ///
    ///   1. flatten nested unions
    ///   2. drop `never` members
    ///   3. dedup by canonical key, not by pool index
    ///   4. coalesce mutually assignable members to the first written
    ///   5. drop a member strictly assignable to another member
    ///   6. keep survivors in first-appearance order
    ///   7. one survivor is that type; zero is `never`
    ///
    /// Step 3 is why the canonical key exists: the pool does not intern, so
    /// index equality left two separately built `{ id: string }` records as two
    /// members of one union.
    ///
    /// There is no member cap. D1 section 3 asked for one - fail closed past
    /// sixteen, because storing the members raw produces a type whose key is
    /// not canonical - and the corpus says the premise was wrong. Sixteen was
    /// the width of a scratch buffer, never a language limit, and a schema enum
    /// is routinely wider: `parseTypeText keeps unions wider than thirty two
    /// members` and `TypeChecker tracks schema enum members beyond 32 values`
    /// are both existing tests. Normalizing on the heap removes the buffer and
    /// with it the reason for the cap, so every survivor is deduped by key and
    /// the only remaining bound is what the node's u16 count can address.
    pub fn addUnion(self: *TypePool, allocator: std.mem.Allocator, union_members: []const TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        if (union_members.len == 1) return union_members[0];

        var flat: std.ArrayListUnmanaged(TypeIndex) = .empty;
        defer flat.deinit(allocator);
        self.flattenUnionInto(allocator, union_members, &flat, 0) catch return self.failIndex(error.OutOfMemory);

        var survivors: std.ArrayListUnmanaged(TypeIndex) = .empty;
        defer survivors.deinit(allocator);

        const only_literals = for (flat.items) |member| {
            if (member == null_type_idx or member == self.idx_never) continue;
            switch (self.getTag(member) orelse break false) {
                .t_literal_string, .t_literal_number, .t_literal_bool => if (self.isNominal(member)) break false,
                // exhaustive: any other type may subsume a member.
                else => break false,
            }
        } else true;

        if (only_literals) {
            // Distinct plain literals cannot subsume each other. Exact value
            // deduplication therefore completes steps 3 through 5.
            var strings: std.StringHashMapUnmanaged(void) = .empty;
            defer strings.deinit(allocator);
            var scalars: std.AutoHashMapUnmanaged(struct { TypeTag, u16 }, void) = .empty;
            defer scalars.deinit(allocator);

            for (flat.items) |member| {
                if (member == null_type_idx or member == self.idx_never) continue;
                const node = self.nodes.items[member];
                const repeated = if (self.getLiteralStringValue(member)) |value|
                    // The map borrows stable pool storage for this normalization.
                    (strings.getOrPut(allocator, value) catch return self.failIndex(error.OutOfMemory)).found_existing
                else
                    (scalars.getOrPut(allocator, .{ node.tag, node.data.a }) catch return self.failIndex(error.OutOfMemory)).found_existing;
                if (repeated) continue;
                survivors.append(allocator, member) catch return self.failIndex(error.OutOfMemory);
            }
        } else {
            // Steps 2 and 3. A wide union finds a repeat by its key in a set, with
            // the same answer as `structurallyEqual`.
            const wide = flat.items.len > 16;
            var keys: std.StringHashMapUnmanaged(void) = .empty;
            defer keys.deinit(allocator);
            for (flat.items) |member| {
                if (member == null_type_idx) continue;
                if (member == self.idx_never) continue;
                const duplicate = if (wide) repeated: {
                    const key = type_key.typeKey(self, allocator, member) catch
                        break :repeated std.mem.findScalar(TypeIndex, survivors.items, member) != null;
                    const entry = keys.getOrPut(allocator, key) catch return self.failIndex(error.OutOfMemory);
                    break :repeated entry.found_existing;
                } else for (survivors.items) |kept| {
                    if (type_key.structurallyEqual(self, allocator, kept, member)) break true;
                } else false;
                if (duplicate) continue;
                survivors.append(allocator, member) catch return self.failIndex(error.OutOfMemory);
            }

            // Steps 4 and 5, over the deduped list so the pairwise pass is bounded.
            // A member is dropped when another member subsumes it; when two subsume
            // each other, the earlier one stays, which is what "the first written"
            // means.
            var kept_count: usize = 0;
            outer: for (survivors.items, 0..) |member, i| {
                if (self.canBeSubsumed(member)) for (survivors.items, 0..) |other, j| {
                    if (i == j) continue;
                    if (!self.unionMemberSubsumes(other, member)) continue;
                    if (self.unionMemberSubsumes(member, other) and j > i) continue;
                    continue :outer;
                };
                survivors.items[kept_count] = member;
                kept_count += 1;
            }
            survivors.items.len = kept_count;
        }

        // Step 7.
        if (survivors.items.len == 0) return self.idx_never;
        if (survivors.items.len == 1) return survivors.items[0];

        // Step 6: first-appearance order is display order. The canonical key
        // sorts members, so identity is order-free while the printed type reads
        // the way the author wrote it.
        const start = self.members.items.len;
        if (!fitsU16Range(start, survivors.items.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.members.appendSlice(allocator, survivors.items) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_union,
            .data = .{ .a = @intCast(start), .b = @intCast(survivors.items.len) },
        });
    }

    /// Create an intersection type from members. Single-member intersections
    /// collapse to that member; consecutive duplicate TypeIndexes are dropped.
    /// Empty input returns null_type_idx.
    pub fn addIntersection(self: *TypePool, allocator: std.mem.Allocator, intersection_members: []const TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        if (intersection_members.len == 0) return null_type_idx;

        // When the input has more distinct members than the dedup buffer can
        // hold, skip dedup and append the raw non-null members so no obligation
        // is silently dropped. A dropped target-intersection member is a dropped
        // constraint -> unsound accept in isAssignableTo.
        if (intersection_members.len > 16) {
            var raw_count: usize = 0;
            for (intersection_members) |m| {
                if (m == null_type_idx) continue;
                raw_count += 1;
            }
            if (raw_count == 0) return null_type_idx;
            if (raw_count == 1) {
                for (intersection_members) |m| {
                    if (m != null_type_idx) return m;
                }
                return null_type_idx;
            }

            const start_raw = self.members.items.len;
            if (!fitsU16Range(start_raw, raw_count)) {
                return self.failIndex(error.TypePoolCapacityExceeded);
            }
            for (intersection_members) |m| {
                if (m == null_type_idx) continue;
                self.members.append(allocator, m) catch return self.failIndex(error.OutOfMemory);
            }
            return self.addNode(allocator, .{
                .tag = .t_intersection,
                .data = .{ .a = @intCast(start_raw), .b = @intCast(raw_count) },
            });
        }

        var deduped: [16]TypeIndex = undefined;
        var count: usize = 0;
        for (intersection_members) |m| {
            if (m == null_type_idx) continue;
            var seen = false;
            for (deduped[0..count]) |existing| {
                if (existing == m) {
                    seen = true;
                    break;
                }
            }
            if (!seen and count < deduped.len) {
                deduped[count] = m;
                count += 1;
            }
        }
        if (count == 0) return null_type_idx;
        if (count == 1) return deduped[0];

        const start = self.members.items.len;
        if (!fitsU16Range(start, count)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.members.appendSlice(allocator, deduped[0..count]) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_intersection,
            .data = .{ .a = @intCast(start), .b = @intCast(count) },
        });
    }

    /// Create a function type.
    pub fn addFunction(self: *TypePool, allocator: std.mem.Allocator, func_params: []const FuncParam, ret: TypeIndex) TypeIndex {
        return self.addFunctionWithReturn(allocator, func_params, ret);
    }

    /// Create an array type.
    pub fn addArray(self: *TypePool, allocator: std.mem.Allocator, element: TypeIndex) TypeIndex {
        return self.addNode(allocator, .{
            .tag = .t_array,
            .data = .{ .a = element, .b = 0 },
        });
    }

    /// Create a `Dict<K, V>`.
    pub fn addDict(self: *TypePool, allocator: std.mem.Allocator, key: TypeIndex, val: TypeIndex) TypeIndex {
        return self.addNode(allocator, .{
            .tag = .t_dict,
            .data = .{ .a = key, .b = val },
        });
    }

    /// Create a `readonly T[]`. D1 amendment A3 puts the flag in `t_array`'s
    /// otherwise unused `data.b`, so the spec's readonly array becomes
    /// representable without a new tag.
    pub fn addReadonlyArray(self: *TypePool, allocator: std.mem.Allocator, element: TypeIndex) TypeIndex {
        return self.addNode(allocator, .{
            .tag = .t_array,
            .data = .{ .a = element, .b = 1 },
        });
    }

    /// Whether an array type forbids writes through it. False for every
    /// non-array type.
    pub fn isReadonlyArray(self: *const TypePool, idx: TypeIndex) bool {
        if (self.getTag(idx) != .t_array) return false;
        const data = self.getData(idx) orelse return false;
        return data.b == 1;
    }

    /// Whether a tuple type forbids writes through it. False for every
    /// non-tuple type.
    pub fn isReadonlyTuple(self: *const TypePool, idx: TypeIndex) bool {
        if (self.getTag(idx) != .t_tuple) return false;
        return self.nodes.items[idx].readonly_tuple;
    }

    /// Create a `readonly [T, U]` that shares the element list of `tuple`.
    /// Any type that is not a tuple comes back unchanged.
    pub fn addReadonlyTuple(self: *TypePool, allocator: std.mem.Allocator, tuple: TypeIndex) TypeIndex {
        if (self.getTag(tuple) != .t_tuple or self.isReadonlyTuple(tuple)) return tuple;
        const data = self.getData(tuple) orelse return tuple;
        return self.addNode(allocator, .{ .tag = .t_tuple, .data = data, .readonly_tuple = true });
    }

    /// Create a tuple type.
    pub fn addTuple(self: *TypePool, allocator: std.mem.Allocator, elements: []const TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const start = self.members.items.len;
        if (!fitsU16Range(start, elements.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.members.appendSlice(allocator, elements) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_tuple,
            .data = .{ .a = @intCast(start), .b = @intCast(elements.len) },
        });
    }

    /// Create a nullable type (T | null | undefined).
    pub fn addNullable(self: *TypePool, allocator: std.mem.Allocator, inner: TypeIndex) TypeIndex {
        return self.addNode(allocator, .{
            .tag = .t_nullable,
            .data = .{ .a = inner, .b = 0 },
        });
    }

    /// Create a named type reference.
    pub fn addRef(self: *TypePool, allocator: std.mem.Allocator, name: []const u8) TypeIndex {
        const n = self.addName(allocator, name);
        return self.addNode(allocator, .{
            .tag = .t_ref,
            .data = .{ .a = n.start, .b = @as(u16, n.len) },
        });
    }

    pub const RecursiveType = struct { ref: TypeIndex, body: TypeIndex = null_type_idx };

    /// Name a recursive type of another module. The number after `#` keeps the
    /// name apart from each other type, and a message does not print it.
    /// `setRecursiveBody` follows when the body is complete.
    pub fn addRecursiveType(self: *TypePool, allocator: std.mem.Allocator, name: []const u8) TypeIndex {
        const ref = self.addRef(allocator, name);
        self.recursive_types.append(allocator, .{ .ref = ref }) catch self.recordFailure(error.OutOfMemory);
        return ref;
    }

    pub fn setRecursiveBody(self: *TypePool, ref: TypeIndex, body: TypeIndex) void {
        for (self.recursive_types.items) |*entry| {
            if (entry.ref == ref) entry.body = body;
        }
    }

    pub fn dropRecursiveType(self: *TypePool, ref: TypeIndex) void {
        for (self.recursive_types.items, 0..) |entry, i| {
            if (entry.ref == ref) {
                _ = self.recursive_types.swapRemove(i);
                return;
            }
        }
    }

    /// The recursive type that the reference `idx` names, or null when it names none.
    pub fn recursiveType(self: *const TypePool, idx: TypeIndex) ?RecursiveType {
        for (self.recursive_types.items) |entry| {
            if (entry.ref == idx) return entry;
        }
        return null;
    }

    pub fn recursiveTypeNamed(self: *const TypePool, name: []const u8) ?RecursiveType {
        for (self.recursive_types.items) |entry| {
            if (std.mem.eql(u8, self.getRefName(entry.ref), name)) return entry;
        }
        return null;
    }

    /// Whether a value of type `idx` can hold no function. That is true for a
    /// scalar, and for an array, a tuple, a Dict, or a union of scalars. A
    /// record can hold one, because its value can have a field that the record
    /// type does not name.
    pub fn holdsNoFunction(self: *const TypePool, idx: TypeIndex) bool {
        return switch (self.getTag(idx) orelse return false) {
            .t_boolean, .t_number, .t_string, .t_null, .t_bytes, .t_undefined, .t_never => true,
            .t_literal_string, .t_literal_number, .t_literal_bool, .t_template_literal => true,
            .t_array => self.holdsNoFunction(self.getArrayElement(idx)),
            .t_dict => self.holdsNoFunction(self.getDictKey(idx)) and self.holdsNoFunction(self.getDictValue(idx)),
            .t_nullable => self.holdsNoFunction(self.getNullableInner(idx)),
            .t_tuple => for (self.getTupleElements(idx)) |element| {
                if (!self.holdsNoFunction(element)) break false;
            } else true,
            .t_union => for (self.getUnionMembers(idx)) |member| {
                if (!self.holdsNoFunction(member)) break false;
            } else true,
            .t_function, .t_record, .t_intersection => false,
            .t_unknown_type, .t_error, .t_void => false,
            .t_ref, .t_generic_param, .t_generic_app => false,
        };
    }

    /// Create a literal string type. Equal literals share one node: the checker
    /// re-infers a prefix once per enclosing expression, so a fresh node per
    /// call grew the pool quadratically with chain length.
    pub fn addLiteralString(self: *TypePool, allocator: std.mem.Allocator, value: []const u8) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        // Key and compare the whole value: a name past 255 bytes fails closed in addName.
        const key = std.hash.Wyhash.hash(0, value) | (3 << 62);
        if (self.literal_memo.get(key)) |found| {
            const node = self.nodes.items[found];
            if (node.tag == .t_literal_string and
                std.mem.eql(u8, self.getName(node.data.a, @intCast(node.data.b)), value)) return found;
        }
        const n = self.addName(allocator, value);
        const idx = self.addNode(allocator, .{
            .tag = .t_literal_string,
            .data = .{ .a = n.start, .b = @as(u16, n.len) },
        });
        return self.memoLiteral(allocator, key, idx);
    }

    /// Create a literal number type. Equal literals share one node.
    pub fn addLiteralNumber(self: *TypePool, allocator: std.mem.Allocator, value: i16) TypeIndex {
        const a: u16 = @bitCast(value);
        return self.addScalarLiteral(allocator, .t_literal_number, a, 1);
    }

    /// Create a literal boolean type. Equal literals share one node.
    pub fn addLiteralBool(self: *TypePool, allocator: std.mem.Allocator, value: bool) TypeIndex {
        return self.addScalarLiteral(allocator, .t_literal_bool, if (value) 1 else 0, 2);
    }

    fn addScalarLiteral(self: *TypePool, allocator: std.mem.Allocator, tag: TypeTag, a: u16, kind: u64) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const key = (kind << 32) | a;
        if (self.literal_memo.get(key)) |found| return found;
        const idx = self.addNode(allocator, .{ .tag = tag, .data = .{ .a = a, .b = 0 } });
        return self.memoLiteral(allocator, key, idx);
    }

    fn memoLiteral(self: *TypePool, allocator: std.mem.Allocator, key: u64, idx: TypeIndex) TypeIndex {
        if (idx == null_type_idx) return idx;
        self.literal_memo.put(allocator, key, idx) catch return self.failIndex(error.OutOfMemory);
        return idx;
    }

    /// Create a generic type parameter.
    /// Create a generic type parameter.
    /// Constraint is stored separately in TypeEnv (to avoid complicating TypeData).
    pub fn addGenericParam(self: *TypePool, allocator: std.mem.Allocator, name: []const u8) TypeIndex {
        const n = self.addName(allocator, name);
        return self.addNode(allocator, .{
            .tag = .t_generic_param,
            .data = .{ .a = n.start, .b = @as(u16, n.len) },
        });
    }

    /// Instantiate a type by substituting generic parameters with concrete types.
    /// substitutions maps generic param names (via name pool) to concrete TypeIndices.
    /// Depth limit prevents infinite recursion (no recursive types in this subset).
    pub fn instantiate(
        self: *TypePool,
        allocator: std.mem.Allocator,
        idx: TypeIndex,
        param_names: []const []const u8,
        param_types: []const TypeIndex,
        depth: u8,
    ) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        if (idx == null_type_idx or depth > 8) return idx;
        const tag = self.getTag(idx) orelse return idx;

        switch (tag) {
            .t_generic_param, .t_ref => {
                const name = self.getRefName(idx);
                for (param_names, 0..) |pn, i| {
                    if (std.mem.eql(u8, name, pn) and i < param_types.len) {
                        return param_types[i];
                    }
                }
                return idx;
            },
            .t_record => {
                // Copy fields before the loop: getRecordFields returns a slice
                // into the pool's shared fields list, which a nested instantiate
                // (addRecord -> appendSlice) may reallocate, dangling the slice
                // mid-loop (UAF / garbage TypeIndex).
                const live = self.getRecordFields(idx);
                const new_fields = allocator.alloc(RecordField, live.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_fields);
                @memcpy(new_fields, live);
                for (0..new_fields.len) |i| {
                    new_fields[i].type_idx = self.instantiate(allocator, new_fields[i].type_idx, param_names, param_types, depth + 1);
                }
                var instantiated = self.addRecord(allocator, new_fields);
                // The instance of a marked Result record is a Result too: the
                // mark is the identity that every Result consumer tests.
                if (self.isResultRecord(idx)) instantiated = self.markResultRecord(allocator, instantiated);
                return self.copyUnknownFieldMetadata(allocator, idx, instantiated);
            },
            .t_array => {
                const elem = self.getArrayElement(idx);
                const new_elem = self.instantiate(allocator, elem, param_names, param_types, depth + 1);
                if (new_elem == elem) return idx;
                // `addArray` writes `data.b = 0`, which is the readonly flag.
                // Rebuilding a canonical `readonly T[]` through it would make
                // the instantiated array mutable, so a parameter could write
                // through a value the author declared read-only.
                return if (self.isReadonlyArray(idx))
                    self.addReadonlyArray(allocator, new_elem)
                else
                    self.addArray(allocator, new_elem);
            },
            .t_union => {
                // Copy members before the loop (shared members list may realloc).
                const live = self.getUnionMembers(idx);
                const new_members = allocator.alloc(TypeIndex, live.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_members);
                @memcpy(new_members, live);
                var changed = false;
                for (new_members) |*m| {
                    const old = m.*;
                    m.* = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (m.* != old) changed = true;
                }
                if (!changed) return idx;
                return self.addUnion(allocator, new_members);
            },
            .t_intersection => {
                // Copy members before the loop (shared members list may realloc).
                const live = self.getIntersectionMembers(idx);
                const new_members = allocator.alloc(TypeIndex, live.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_members);
                @memcpy(new_members, live);
                var changed = false;
                for (new_members) |*m| {
                    const old = m.*;
                    m.* = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (m.* != old) changed = true;
                }
                if (!changed) return idx;
                return self.addIntersection(allocator, new_members);
            },
            .t_tuple => {
                // Copy elements before the loop (shared members list may realloc).
                const live = self.getTupleElements(idx);
                const new_elems = allocator.alloc(TypeIndex, live.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_elems);
                @memcpy(new_elems, live);
                var changed = false;
                for (new_elems) |*e| {
                    const old = e.*;
                    e.* = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (e.* != old) changed = true;
                }
                if (!changed) return idx;
                const rebuilt = self.addTuple(allocator, new_elems);
                return if (self.isReadonlyTuple(idx)) self.addReadonlyTuple(allocator, rebuilt) else rebuilt;
            },
            .t_function => {
                // Copy params before the loop (shared params list may realloc).
                const info = self.getFunctionInfo(idx);
                const new_params = allocator.alloc(FuncParam, info.params.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_params);
                @memcpy(new_params, info.params);
                var changed = false;
                for (new_params) |*p| {
                    const old = p.type_idx;
                    p.type_idx = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (p.type_idx != old) changed = true;
                }
                const new_ret = self.instantiate(allocator, info.ret, param_names, param_types, depth + 1);
                if (!changed and new_ret == info.ret) return idx;
                return self.addFunctionWithReturn(allocator, new_params, new_ret);
            },
            .t_nullable => {
                const inner = self.getNullableInner(idx);
                const new_inner = self.instantiate(allocator, inner, param_names, param_types, depth + 1);
                if (new_inner == inner) return idx;
                return self.addNullable(allocator, new_inner);
            },
            .t_dict => {
                const key = self.getDictKey(idx);
                const val = self.getDictValue(idx);
                const new_key = self.instantiate(allocator, key, param_names, param_types, depth + 1);
                const new_val = self.instantiate(allocator, val, param_names, param_types, depth + 1);
                if (new_key == key and new_val == val) return idx;
                return self.addDict(allocator, new_key, new_val);
            },
            .t_template_literal => {
                // Copy parts before recursing: `getTemplateParts` borrows from
                // `self.template_parts`, which nested `instantiate` calls may
                // reallocate.
                const live = self.getTemplateParts(idx);
                const new_parts = allocator.alloc(TemplatePart, live.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_parts);
                @memcpy(new_parts, live);
                var changed = false;
                for (new_parts) |*part| {
                    if (part.kind != .type_slot) continue;
                    const old = part.type_idx;
                    part.type_idx = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (part.type_idx != old) changed = true;
                }
                if (!changed) return idx;
                return self.addTemplateLiteral(allocator, new_parts);
            },
            .t_generic_app => {
                // Copy args before the loop (shared members list may realloc on
                // a nested instantiate -> addGenericApp/addArray).
                const info = self.getGenericAppInfo(idx);
                const new_args = allocator.alloc(TypeIndex, info.args.len) catch {
                    return self.failIndex(error.OutOfMemory);
                };
                defer allocator.free(new_args);
                @memcpy(new_args, info.args);
                var changed = false;
                for (new_args) |*arg| {
                    const old = arg.*;
                    arg.* = self.instantiate(allocator, old, param_names, param_types, depth + 1);
                    if (arg.* != old) changed = true;
                }
                if (!changed) return idx;
                return self.addGenericApp(allocator, info.base, new_args);
            },
            else => return idx,
        }
    }

    /// Create a generic application (e.g., Array<number>).
    pub fn addGenericApp(self: *TypePool, allocator: std.mem.Allocator, base: TypeIndex, type_args: []const TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        // Layout: members[start] = count, members[start+1..start+1+count] = type args.
        // Storing count inline avoids the 8-bit truncation of the previous (start&0xFF)|(count<<8) scheme.
        const start = self.members.items.len;
        if (!fitsU16(start) or !fitsU16(type_args.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.members.append(allocator, @intCast(type_args.len)) catch return self.failIndex(error.OutOfMemory);
        self.members.appendSlice(allocator, type_args) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_generic_app,
            .data = .{ .a = base, .b = @intCast(start) },
        });
    }

    // -------------------------------------------------------------------
    // Accessors for compound types
    // -------------------------------------------------------------------

    /// Get record fields.
    pub fn getRecordFields(self: *const TypePool, idx: TypeIndex) []const RecordField {
        const data = self.getData(idx) orelse return &.{};
        if (self.getTag(idx) != .t_record) return &.{};
        const start = data.a;
        const count = data.b;
        const end: usize = @as(usize, start) + @as(usize, count);
        if (end > self.fields.items.len) return &.{};
        return self.fields.items[start..end];
    }

    /// Get union members.
    pub fn getUnionMembers(self: *const TypePool, idx: TypeIndex) []const TypeIndex {
        const data = self.getData(idx) orelse return &.{};
        if (self.getTag(idx) != .t_union) return &.{};
        const start = data.a;
        const count = data.b;
        const end: usize = @as(usize, start) + @as(usize, count);
        if (end > self.members.items.len) return &.{};
        return self.members.items[start..end];
    }

    /// Get intersection members.
    pub fn getIntersectionMembers(self: *const TypePool, idx: TypeIndex) []const TypeIndex {
        const data = self.getData(idx) orelse return &.{};
        if (self.getTag(idx) != .t_intersection) return &.{};
        const start = data.a;
        const count = data.b;
        const end: usize = @as(usize, start) + @as(usize, count);
        if (end > self.members.items.len) return &.{};
        return self.members.items[start..end];
    }

    /// Get tuple elements.
    pub fn getTupleElements(self: *const TypePool, idx: TypeIndex) []const TypeIndex {
        const data = self.getData(idx) orelse return &.{};
        if (self.getTag(idx) != .t_tuple) return &.{};
        const start = data.a;
        const count = data.b;
        const end: usize = @as(usize, start) + @as(usize, count);
        if (end > self.members.items.len) return &.{};
        return self.members.items[start..end];
    }

    /// Look up a record field by name. Returns the field if found.
    pub fn lookupRecordField(self: *const TypePool, idx: TypeIndex, field_name: []const u8) ?RecordField {
        const fields = self.getRecordFields(idx);
        for (fields) |field| {
            if (std.mem.eql(u8, self.getName(field.name_start, field.name_len), field_name)) {
                return field;
            }
        }
        return null;
    }

    /// Create a new record type with all fields marked readonly (Readonly<T> utility).
    pub fn makeReadonly(self: *TypePool, allocator: std.mem.Allocator, idx: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const fields = self.getRecordFields(idx);
        if (fields.len == 0) return idx;
        const ro_fields = allocator.alloc(RecordField, fields.len) catch {
            return self.failIndex(error.OutOfMemory);
        };
        defer allocator.free(ro_fields);
        @memcpy(ro_fields, fields);
        for (ro_fields) |*field| {
            field.readonly = true;
        }
        return self.copyUnknownFieldMetadata(allocator, idx, self.addRecord(allocator, ro_fields));
    }

    /// Create a new record type with all fields optional (Partial<T> utility).
    pub fn makePartial(self: *TypePool, allocator: std.mem.Allocator, idx: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const fields = self.getRecordFields(idx);
        if (fields.len == 0) return idx;
        const out = allocator.alloc(RecordField, fields.len) catch {
            return self.failIndex(error.OutOfMemory);
        };
        defer allocator.free(out);
        @memcpy(out, fields);
        for (out) |*field| {
            field.optional = true;
        }
        return self.copyUnknownFieldMetadata(allocator, idx, self.addRecord(allocator, out));
    }

    /// Create a new record type with all fields required (Required<T> utility).
    pub fn makeRequired(self: *TypePool, allocator: std.mem.Allocator, idx: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const fields = self.getRecordFields(idx);
        if (fields.len == 0) return idx;
        const out = allocator.alloc(RecordField, fields.len) catch {
            return self.failIndex(error.OutOfMemory);
        };
        defer allocator.free(out);
        @memcpy(out, fields);
        for (out) |*field| {
            field.optional = false;
        }
        return self.copyUnknownFieldMetadata(allocator, idx, self.addRecord(allocator, out));
    }

    /// Create a new record type with only the named fields (Pick<T, Keys>).
    /// `keys_idx` is a string literal or a union of string literals. A
    /// non-literal key argument or non-record source returns the source
    /// unchanged.
    pub fn pickFields(self: *TypePool, allocator: std.mem.Allocator, record_idx: TypeIndex, keys_idx: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const fields = self.getRecordFields(record_idx);
        if (fields.len == 0) {
            var saw_literal_key = false;
            _ = self.stringKeySetContains(keys_idx, "", &saw_literal_key);
            return if (saw_literal_key) self.addRecord(allocator, &.{}) else record_idx;
        }

        var out: std.ArrayListUnmanaged(RecordField) = .empty;
        defer out.deinit(allocator);

        var saw_literal_key = false;
        for (fields) |field| {
            const name = self.getName(field.name_start, field.name_len);
            if (self.stringKeySetContains(keys_idx, name, &saw_literal_key)) {
                out.append(allocator, field) catch return self.failIndex(error.OutOfMemory);
            }
        }

        if (!saw_literal_key) return record_idx;
        // Pick names a finite output key set. It closes an inferred unknown
        // record to those selected fields instead of retaining other fields.
        return self.addRecord(allocator, out.items);
    }

    /// Create a new record type without the named fields (Omit<T, Keys>).
    /// `keys_idx` is a string literal or a union of string literals. A
    /// non-literal key argument or non-record source returns the source
    /// unchanged.
    pub fn omitFields(self: *TypePool, allocator: std.mem.Allocator, record_idx: TypeIndex, keys_idx: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const fields = self.getRecordFields(record_idx);
        if (fields.len == 0) return record_idx;

        var out: std.ArrayListUnmanaged(RecordField) = .empty;
        defer out.deinit(allocator);

        var saw_literal_key = false;
        for (fields) |field| {
            const name = self.getName(field.name_start, field.name_len);
            if (!self.stringKeySetContains(keys_idx, name, &saw_literal_key)) {
                out.append(allocator, field) catch return self.failIndex(error.OutOfMemory);
            }
        }

        if (!saw_literal_key) return record_idx;
        return self.copyUnknownFieldMetadata(allocator, record_idx, self.addRecord(allocator, out.items));
    }

    /// Check whether a Pick/Omit key argument contains a field name. Literal
    /// keys may be provided as one string literal or a union of string literals.
    /// Non-literal members are ignored but do not cap the number of literal keys.
    fn stringKeySetContains(self: *const TypePool, keys_idx: TypeIndex, field_name: []const u8, saw_literal_key: *bool) bool {
        const tag = self.getTag(keys_idx) orelse return false;
        if (tag == .t_literal_string) {
            if (self.getLiteralStringValue(keys_idx)) |v| {
                saw_literal_key.* = true;
                return std.mem.eql(u8, field_name, v);
            }
            return false;
        }
        if (tag == .t_union) {
            for (self.getUnionMembers(keys_idx)) |m| {
                if (self.stringKeySetContains(m, field_name, saw_literal_key)) return true;
            }
        }
        return false;
    }

    /// Get the string value of a literal string type.
    pub fn getLiteralStringValue(self: *const TypePool, idx: TypeIndex) ?[]const u8 {
        if (self.getTag(idx) != .t_literal_string) return null;
        const data = self.getData(idx) orelse return null;
        return self.getName(data.a, @intCast(data.b));
    }

    /// Create a template literal type from parts.
    /// TypeData: a = parts_start, b = parts_count.
    pub fn addTemplateLiteral(self: *TypePool, allocator: std.mem.Allocator, parts: []const TemplatePart) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const start = self.template_parts.items.len;
        if (!fitsU16Range(start, parts.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.template_parts.appendSlice(allocator, parts) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_template_literal,
            .data = .{ .a = @intCast(start), .b = @intCast(parts.len) },
        });
    }

    /// Get the parts of a template literal type.
    pub fn getTemplateParts(self: *const TypePool, idx: TypeIndex) []const TemplatePart {
        if (self.getTag(idx) != .t_template_literal) return &.{};
        const data = self.getData(idx) orelse return &.{};
        const start = data.a;
        const count = data.b;
        const end: usize = @as(usize, start) + @as(usize, count);
        if (end > self.template_parts.items.len) return &.{};
        return self.template_parts.items[start..end];
    }

    /// Check if a literal string matches a template literal type pattern.
    /// E.g., "/api/users" matches `/api/${string}`.
    pub fn matchesTemplateLiteral(self: *const TypePool, literal_idx: TypeIndex, template_idx: TypeIndex) bool {
        const literal_val = self.getLiteralStringValue(literal_idx) orelse return false;
        const parts = self.getTemplateParts(template_idx);
        if (parts.len == 0) return false;

        var pos: usize = 0;
        for (parts, 0..) |part, i| {
            if (part.kind == .literal) {
                const segment = self.getName(part.name_start, part.name_len);
                if (pos + segment.len > literal_val.len) return false;
                if (!std.mem.eql(u8, literal_val[pos .. pos + segment.len], segment)) return false;
                pos += segment.len;
            } else {
                // Type slot (e.g., ${string}): matches any characters
                // If this is the last part, consume the rest
                if (i + 1 >= parts.len) {
                    pos = literal_val.len;
                } else {
                    // Find the next literal segment
                    const next = parts[i + 1];
                    if (next.kind == .literal) {
                        const next_seg = self.getName(next.name_start, next.name_len);
                        // Find the next literal segment in the remaining string
                        if (std.mem.find(u8, literal_val[pos..], next_seg)) |found| {
                            pos += found;
                        } else {
                            return false;
                        }
                    }
                }
            }
        }
        return pos == literal_val.len;
    }

    /// Find a union member whose discriminant field matches a literal string value.
    /// For a union like { kind: "ok", value: string } | { kind: "err", error: string },
    /// calling findUnionMemberByDiscriminant(union_idx, "kind", "ok") returns the first member.
    pub fn findUnionMemberByDiscriminant(
        self: *const TypePool,
        union_idx: TypeIndex,
        field_name: []const u8,
        literal_value: []const u8,
    ) ?TypeIndex {
        const members = self.getUnionMembers(union_idx);
        if (members.len == 0) return null;
        for (members) |member| {
            const fields = self.getRecordFields(member);
            for (fields) |field| {
                const name = self.getName(field.name_start, field.name_len);
                if (!std.mem.eql(u8, name, field_name)) continue;
                const val = self.getLiteralStringValue(field.type_idx) orelse continue;
                if (std.mem.eql(u8, val, literal_value)) return member;
            }
        }
        return null;
    }

    /// Return a new union with the specified member excluded.
    /// If only one member remains, returns that member directly.
    pub fn excludeUnionMember(
        self: *TypePool,
        allocator: std.mem.Allocator,
        union_idx: TypeIndex,
        exclude: TypeIndex,
    ) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        const members = self.getUnionMembers(union_idx);
        if (members.len == 0) return union_idx;
        const remaining = allocator.alloc(TypeIndex, members.len) catch {
            return self.failIndex(error.OutOfMemory);
        };
        defer allocator.free(remaining);
        var count: usize = 0;
        for (members) |member| {
            if (member != exclude) {
                remaining[count] = member;
                count += 1;
            }
        }
        if (count == 0) return null_type_idx;
        if (count == 1) return remaining[0];
        return self.addUnion(allocator, remaining[0..count]);
    }

    /// Get function params and return type.
    /// Layout: data.a = (param_start & 0x0FFF) | (count << 12), data.b = return type index.
    pub fn getFunctionInfo(self: *const TypePool, idx: TypeIndex) struct { params: []const FuncParam, ret: TypeIndex } {
        const data = self.getData(idx) orelse return .{ .params = &.{}, .ret = null_type_idx };
        if (self.getTag(idx) != .t_function) return .{ .params = &.{}, .ret = null_type_idx };
        const param_start: u16 = data.a & 0x0FFF;
        const param_count: u16 = data.a >> 12;
        const ret = data.b;
        if (param_start + param_count > self.params.items.len) return .{ .params = &.{}, .ret = ret };
        return .{
            .params = self.params.items[param_start .. param_start + param_count],
            .ret = ret,
        };
    }

    /// Create a function type with params and return type.
    pub fn addFunctionWithReturn(self: *TypePool, allocator: std.mem.Allocator, func_params: []const FuncParam, ret: TypeIndex) TypeIndex {
        if (self.isPoisoned()) return null_type_idx;
        // param_start (12 bits) and count (4 bits) are packed into data.a. If the
        // shared params list has grown past 0x0FFF, a clamped param_start would
        // mis-slice into another function's params, and count > 15 cannot be
        // represented. Fail closed rather than creating a callable-looking
        // function with silently dropped parameters.
        const param_start = self.params.items.len;
        if (!fitsPackedFunction(param_start, func_params.len)) {
            return self.failIndex(error.TypePoolCapacityExceeded);
        }
        self.params.appendSlice(allocator, func_params) catch return self.failIndex(error.OutOfMemory);
        return self.addNode(allocator, .{
            .tag = .t_function,
            .data = .{
                .a = @as(u16, @intCast(param_start)) | (@as(u16, @intCast(func_params.len)) << 12),
                .b = ret,
            },
        });
    }

    /// Get the array element type.
    pub fn getArrayElement(self: *const TypePool, idx: TypeIndex) TypeIndex {
        const data = self.getData(idx) orelse return null_type_idx;
        if (self.getTag(idx) != .t_array) return null_type_idx;
        return data.a;
    }

    pub fn getDictKey(self: *const TypePool, idx: TypeIndex) TypeIndex {
        const data = self.getData(idx) orelse return null_type_idx;
        if (self.getTag(idx) != .t_dict) return null_type_idx;
        return data.a;
    }

    pub fn getDictValue(self: *const TypePool, idx: TypeIndex) TypeIndex {
        const data = self.getData(idx) orelse return null_type_idx;
        if (self.getTag(idx) != .t_dict) return null_type_idx;
        return data.b;
    }

    /// Get the nullable inner type.
    pub fn getNullableInner(self: *const TypePool, idx: TypeIndex) TypeIndex {
        const data = self.getData(idx) orelse return null_type_idx;
        if (self.getTag(idx) != .t_nullable) return null_type_idx;
        return data.a;
    }

    /// Get reference name.
    pub fn getRefName(self: *const TypePool, idx: TypeIndex) []const u8 {
        const data = self.getData(idx) orelse return "";
        const tag = self.getTag(idx) orelse return "";
        if (tag != .t_ref and tag != .t_generic_param) return "";
        return self.getName(data.a, @intCast(data.b));
    }

    /// Get generic application base and type arguments.
    pub fn getGenericAppInfo(self: *const TypePool, idx: TypeIndex) struct { base: TypeIndex, args: []const TypeIndex } {
        const data = self.getData(idx) orelse return .{ .base = null_type_idx, .args = &.{} };
        if (self.getTag(idx) != .t_generic_app) return .{ .base = null_type_idx, .args = &.{} };
        const start = data.b;
        if (start >= self.members.items.len) return .{ .base = data.a, .args = &.{} };
        const count: u16 = self.members.items[start];
        const args_start: usize = @as(usize, start) + 1;
        const args_end: usize = args_start + @as(usize, count);
        if (args_end > self.members.items.len) return .{ .base = data.a, .args = &.{} };
        return .{ .base = data.a, .args = self.members.items[args_start..args_end] };
    }

    // -------------------------------------------------------------------
    // Structural subtyping
    // -------------------------------------------------------------------

    /// A way to look up what a named type names, supplied by whoever holds the
    /// alias table. `resolve` answers the type `idx` names, or `idx` unchanged
    /// when the name is not one it knows - so an unresolved name stays
    /// unresolved and amendment A1 still refuses it.
    pub const RefResolver = struct {
        ctx: *const anyopaque,
        resolve: *const fn (*const anyopaque, TypeIndex) TypeIndex,

        fn apply(self: RefResolver, idx: TypeIndex) TypeIndex {
            return self.resolve(self.ctx, idx);
        }
    };

    /// The state of one comparison. It makes a recursive type terminate.
    ///
    /// D1 amendment A2: a pair that is under comparison counts as assignable,
    /// the standard equirecursive coinductive rule. Without it a contractive
    /// recursive alias recurses until the stack ends.
    const AssignCtx = struct {
        const Pair = struct { source: TypeIndex, target: TypeIndex };

        const Pairs = struct {
            const capacity = 2048;

            items: [capacity]Pair = undefined,
            len: usize = 0,

            fn holds(self: *const Pairs, pair: Pair) bool {
                for (self.items[0..self.len]) |item| {
                    if (item.source == pair.source and item.target == pair.target) return true;
                }
                return false;
            }

            fn add(self: *Pairs, pair: Pair) bool {
                if (self.len == capacity) return false;
                self.items[self.len] = pair;
                self.len += 1;
                return true;
            }
        };

        /// A comparison past one of these limits answers "no". The first limit
        /// protects the stack, and the second limits the time.
        const max_depth = 256;
        const max_comparisons = 1 << 16;

        /// How a `t_ref` reaches the type its name names. The pool holds no
        /// alias table - that lives in `TypeEnv` - so without this the only
        /// resolution a comparison gets is whatever the caller did to the two
        /// indices it passed in, which reaches a top-level name and nothing
        /// nested. `Todo` as a return type resolved; the `Todo` inside `Todo[]`
        /// did not, and only the amendment-A1 fail-open below made the two
        /// spellings look alike.
        resolver: ?RefResolver = null,
        /// The pairs under comparison, and each pair that fits when they do.
        assumed: Pairs = .{},
        /// The pairs that do not fit.
        refuted: Pairs = .{},
        depth: usize = 0,
        comparisons: usize = 0,
        /// Set when a limit gave an answer. A "no" can then be wrong, so no
        /// later refusal enters `refuted`.
        exhausted: bool = false,
    };

    /// Check if `source` type is assignable to `target` type.
    /// Implements structural subtyping: source is assignable if it has at least
    /// all the fields/members of target with compatible types.
    ///
    /// An unresolved name on either side is **not** assignable (D1 amendment
    /// A1). The pool cannot resolve a `t_ref` - that needs the `TypeEnv` - and
    /// answering true because it could not look is the fail-open the profile's
    /// "never falls back to unknown" gate exists to forbid. A caller that wants
    /// to tell an unresolved name apart from a real mismatch asks
    /// `firstUnresolvedName`.
    pub fn isAssignableTo(self: *const TypePool, source: TypeIndex, target: TypeIndex) bool {
        var ctx = AssignCtx{};
        return self.assignableIn(&ctx, source, target);
    }

    /// `isAssignableTo` with a way to resolve named types, so a `t_ref` nested
    /// inside an array, a record field, or a function's return type reaches its
    /// definition the same way a top-level one does.
    pub fn isAssignableToWith(
        self: *const TypePool,
        source: TypeIndex,
        target: TypeIndex,
        resolver: RefResolver,
    ) bool {
        var ctx = AssignCtx{ .resolver = resolver };
        return self.assignableIn(&ctx, source, target);
    }

    fn assignableIn(self: *const TypePool, ctx: *AssignCtx, source_name: TypeIndex, target_name: TypeIndex) bool {
        const source = self.resolveMember(ctx, source_name);
        const target = self.resolveMember(ctx, target_name);
        if (source == target) return true;
        if (!self.holdsTypes(source) and !self.holdsTypes(target)) return self.assignableStep(ctx, source, target);

        const pair: AssignCtx.Pair = .{ .source = source, .target = target };
        if (ctx.assumed.holds(pair)) return true;
        if (ctx.refuted.holds(pair)) return false;

        const assumed_before = ctx.assumed.len;
        if (ctx.depth == AssignCtx.max_depth or ctx.comparisons == AssignCtx.max_comparisons or !ctx.assumed.add(pair)) {
            ctx.exhausted = true;
            return false;
        }
        ctx.comparisons += 1;
        const comparisons_before = ctx.comparisons;
        ctx.depth += 1;
        defer ctx.depth -= 1;
        if (self.assignableStep(ctx, source, target)) return true;

        // Each pair added since then can rest on the assumption that this one
        // fits. A refusal rests on no assumption, because an assumption only
        // lets more pairs fit. A refusal that compared no parts takes one
        // step, so it stays out of `refuted`.
        ctx.assumed.len = assumed_before;
        if (ctx.comparisons != comparisons_before and !ctx.exhausted) ctx.exhausted = !ctx.refuted.add(pair);
        return false;
    }

    /// Whether `idx` is a type with parts, or a name of a type.
    fn holdsTypes(self: *const TypePool, idx: TypeIndex) bool {
        return switch (self.getTag(idx) orelse return false) {
            .t_record, .t_array, .t_tuple, .t_dict, .t_function => true,
            .t_union, .t_intersection, .t_nullable => true,
            .t_ref, .t_generic_app => true,
            // exhaustive: every other tag is a scalar, a literal, or a name
            // with no body. Its comparison takes one step.
            else => false,
        };
    }

    /// Whether `idx` is a name that a resolver can look up: `Todo` or `Box<Todo>`.
    fn namesType(self: *const TypePool, idx: TypeIndex) bool {
        const tag = self.getTag(idx) orelse return false;
        return tag == .t_ref or tag == .t_generic_app;
    }

    fn assignableStep(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        if (source == target) return true;
        // Unknown target accepts anything; null_type_idx means inference
        // produced no result, so skip rather than reject.
        if (target == null_type_idx or target == self.idx_unknown or target == self.idx_json_value) return true;
        if (source == null_type_idx) return true;
        // A refused expression (`t_error`) was already reported where it was
        // refused; reporting it again where its value is used is the second
        // message this type exists to prevent.
        if (source == self.idx_error or target == self.idx_error) return true;

        const src_tag = self.getTag(source) orelse return false;
        const tgt_tag = self.getTag(target) orelse return false;

        // never is assignable to everything (bottom type)
        if (src_tag == .t_never) return true;
        // nothing is assignable to never
        if (tgt_tag == .t_never) return false;

        // D1 amendment A5. The nominal direction is asymmetric and stays that
        // way: `UserId` is assignable to `string`, because a distinct value
        // supports the operations of its base type, and neither `string` nor
        // `OrderId` is assignable to `UserId`. The `UserId` -> `string`
        // direction is not handled here - it falls through to the same-tag
        // rule below, since a nominal node carries its base's tag.
        if (self.isNominal(target) and source != target) {
            // Two nodes branded with the same declared name are the same
            // nominal type. The pool does not intern, so the same
            // `distinct type` resolved twice holds two indices, and index
            // identity alone would call them different types.
            if (self.isNominal(source) and self.sameNominalOrigin(source, target)) {
                if (src_tag != tgt_tag) return false;
                if (src_tag == .t_record) return self.isRecordAssignable(ctx, source, target);
                return true;
            }
            if (src_tag == .t_record and tgt_tag == .t_record) {
                // An object literal is checked structurally against a
                // capability interface's fields, which is how a handler
                // supplies one without naming the type.
                if (self.isNominal(source)) return false;
                return self.isRecordAssignable(ctx, source, target);
            }
            return false;
        }

        // `object` is a name with a rule rather than a definition: it means
        // object-like, and nothing registers it as an alias. Checking it before
        // the same-tag `.t_ref` branch lets nominal/unresolved refs like
        // `Request` satisfy `object` at every depth of the walk, not just when
        // `source` is a structural tag.
        if (tgt_tag == .t_ref and std.mem.eql(u8, self.getRefName(target), "object")) {
            return self.isObjectLikeIn(ctx, source, 0);
        }

        // One type parameter has two forms: `T` alone is a `t_generic_param`,
        // and the `T` in `{ v: T }` is a `t_ref`. The name decides for both. A
        // parameter of a callee does not reach here, because ZTS208 refuses a
        // call that leaves one unbound.
        const src_is_name = src_tag == .t_ref or src_tag == .t_generic_param;
        const tgt_is_name = tgt_tag == .t_ref or tgt_tag == .t_generic_param;
        if (src_is_name and tgt_is_name) {
            return std.mem.eql(u8, self.getRefName(source), self.getRefName(target));
        }

        // Same primitive tags
        if (src_tag == tgt_tag and self.nominalConstruction(source) != .opaque_value) {
            return switch (src_tag) {
                .t_boolean, .t_number, .t_string, .t_bytes, .t_null, .t_undefined, .t_void, .t_unknown_type => true,
                .t_record => self.isRecordAssignable(ctx, source, target),
                // Mutable arrays are invariant in their element type so a wider
                // alias cannot push or store a value that breaks the narrower
                // array's type. Readonly targets stay covariant (`T[]` and
                // `readonly T[]` widen to `readonly U[]`), and `readonly T[]`
                // is never assignable to mutable `T[]`.
                .t_array => blk: {
                    if (self.isReadonlyArray(source) and !self.isReadonlyArray(target)) break :blk false;
                    const src_elem = self.getArrayElement(source);
                    const tgt_elem = self.getArrayElement(target);
                    if (!self.assignableIn(ctx, src_elem, tgt_elem)) break :blk false;
                    if (!self.isReadonlyArray(target)) {
                        break :blk self.assignableIn(ctx, tgt_elem, src_elem);
                    }
                    break :blk true;
                },
                .t_function => self.isFunctionAssignable(ctx, source, target),
                .t_union => self.isUnionAssignableToUnion(ctx, source, target),
                .t_intersection => self.isIntersectionAssignableToIntersection(ctx, source, target),
                .t_nullable => self.assignableIn(ctx, self.getNullableInner(source), self.getNullableInner(target)),
                // A Dict is invariant in its key and covariant in its value.
                // The key decides which entries exist, so widening it would
                // let a lookup that cannot be satisfied type-check; the value
                // is only ever read out, so widening it is sound. Invariance
                // is a usability choice and stays for every key but two. A
                // Dict with a `never` key holds no entry, so it is assignable
                // to every Dict type. A Dict is assignable to a Dict whose key
                // is `unknown`, which is the type that the Dict-consuming
                // exports declare. Both are sound because a Dict is immutable
                // and a lookup of a missing key reads `undefined`.
                .t_dict => blk: {
                    const src_key = self.getDictKey(source);
                    const tgt_key = self.getDictKey(target);
                    if (self.getTag(src_key) == .t_never) break :blk true;
                    if (self.getTag(tgt_key) == .t_unknown_type) {
                        break :blk self.assignableIn(ctx, self.getDictValue(source), self.getDictValue(target));
                    }
                    if (!self.assignableIn(ctx, src_key, tgt_key)) break :blk false;
                    if (!self.assignableIn(ctx, tgt_key, src_key)) break :blk false;
                    break :blk self.assignableIn(ctx, self.getDictValue(source), self.getDictValue(target));
                },
                .t_literal_string, .t_literal_number, .t_literal_bool => self.literalEquals(source, target),
                // Mutable tuples are invariant per slot for the same reason as
                // mutable arrays; readonly tuple targets stay covariant.
                .t_tuple => blk: {
                    if (self.isReadonlyTuple(source) and !self.isReadonlyTuple(target)) break :blk false;
                    const src_elems = self.getTupleElements(source);
                    const tgt_elems = self.getTupleElements(target);
                    if (src_elems.len != tgt_elems.len) break :blk false;
                    const mutable_target = !self.isReadonlyTuple(target);
                    for (src_elems, tgt_elems) |s, t| {
                        if (!self.assignableIn(ctx, s, t)) break :blk false;
                        if (mutable_target and !self.assignableIn(ctx, t, s)) break :blk false;
                    }
                    break :blk true;
                },
                .t_generic_app => blk: {
                    // Two unresolved generic applications are assignable when they
                    // share a base ref name and their type arguments are pairwise
                    // assignable. Avoids spuriously rejecting `Foo<number>` vs an
                    // identically-structured `Foo<number>` from another node.
                    const src_info = self.getGenericAppInfo(source);
                    const tgt_info = self.getGenericAppInfo(target);
                    if (!std.mem.eql(u8, self.getRefName(src_info.base), self.getRefName(tgt_info.base))) break :blk false;
                    if (src_info.args.len != tgt_info.args.len) break :blk false;
                    for (src_info.args, tgt_info.args) |s, t| {
                        if (!self.assignableIn(ctx, s, t)) break :blk false;
                    }
                    break :blk true;
                },
                else => false,
            };
        }

        // Literal types are assignable to their base types
        if (src_tag == .t_literal_string and tgt_tag == .t_string) return true;
        // A template literal type is a pattern over strings, so every value it
        // admits is one. Without this the type could be declared and never
        // used: returning a `` `/api/${string}` `` from a function declared
        // `: string` was refused, and so was binding one to a `string`.
        if (src_tag == .t_template_literal and tgt_tag == .t_string) return true;
        if (src_tag == .t_literal_number and tgt_tag == .t_number) return true;
        if (src_tag == .t_literal_bool and tgt_tag == .t_boolean) return true;

        // A tuple is assignable to `readonly T[]` covariantly. For a mutable
        // `T[]` target, require invariance per slot (and refuse an empty tuple
        // widening to a non-never mutable array) so a wider array alias cannot
        // push or write another type into the tuple. Fresh array literals are
        // widened contextually in `type_checker.zig`.
        if (src_tag == .t_tuple and tgt_tag == .t_array) {
            if (self.isReadonlyTuple(source) and !self.isReadonlyArray(target)) return false;
            const target_element = self.getArrayElement(target);
            const mutable_target = !self.isReadonlyArray(target);
            const elems = self.getTupleElements(source);
            if (mutable_target and elems.len == 0 and self.getTag(target_element) != .t_never) return false;
            for (elems) |element| {
                if (!self.assignableIn(ctx, element, target_element)) return false;
                if (mutable_target and !self.assignableIn(ctx, target_element, element)) return false;
            }
            return true;
        }

        // Literal string assignable to template literal type if it matches the pattern
        if (src_tag == .t_literal_string and tgt_tag == .t_template_literal) {
            return self.matchesTemplateLiteral(source, target);
        }

        // `undefined` is assignable to a nullable type, which is `T | undefined`
        // and nothing more. Spec 5.3: `null` is permitted only where the type
        // explicitly names it, so `null` reaching a `T | undefined` target is a
        // mismatch. It becomes assignable by the union rule below the moment
        // the author writes `T | null`, which parses as a real union member.
        if (tgt_tag == .t_nullable) {
            if (src_tag == .t_undefined) return true;
            if (src_tag == .t_null) return false;
            // A union source is judged member by member against the whole
            // nullable, so its `undefined` member reaches the rule above. The
            // type of a `match` that may fall through is such a union.
            if (src_tag == .t_union) {
                for (self.getUnionMembers(source)) |member| {
                    if (!self.assignableIn(ctx, member, target)) return false;
                }
                return true;
            }
            return self.assignableIn(ctx, source, self.getNullableInner(target));
        }

        // Source is nullable, target is not - not assignable (need narrowing)
        if (src_tag == .t_nullable and tgt_tag != .t_nullable and tgt_tag != .t_union) return false;

        // void is assignable to undefined
        if (src_tag == .t_void and tgt_tag == .t_undefined) return true;
        if (src_tag == .t_undefined and tgt_tag == .t_void) return true;

        // Union target: source must be assignable to at least one member
        if (tgt_tag == .t_union) {
            for (self.getUnionMembers(target)) |member| {
                if (self.assignableIn(ctx, source, member)) return true;
            }
            // No single member holds `T | undefined`. The target does when it
            // holds `T` and also holds `undefined`.
            if (src_tag == .t_nullable) {
                return self.assignableIn(ctx, self.idx_undefined, target) and
                    self.assignableIn(ctx, self.getNullableInner(source), target);
            }
            return false;
        }

        // Union source: every member must be assignable to target
        if (src_tag == .t_union) {
            for (self.getUnionMembers(source)) |member| {
                if (!self.assignableIn(ctx, member, target)) return false;
            }
            return true;
        }

        // Intersection target: source must be assignable to every member
        if (tgt_tag == .t_intersection) {
            for (self.getIntersectionMembers(target)) |member| {
                if (!self.assignableIn(ctx, source, member)) return false;
            }
            return true;
        }

        // Intersection source: any single member may satisfy the target. For
        // structural records, the intersection's members combine into one
        // object shape, so fields may be satisfied across multiple members.
        if (src_tag == .t_intersection) {
            if (tgt_tag == .t_record) {
                return self.isIntersectionAssignableToRecord(ctx, source, target);
            }
            for (self.getIntersectionMembers(source)) |member| {
                if (self.assignableIn(ctx, member, target)) return true;
            }
            return false;
        }

        // D1 amendment A1 is applied: an unresolved name is assignable only to
        // the same name, which the step above decided. `firstUnresolvedName`
        // below is the reporting half, so a caller can tell an unresolved name
        // (ZTS206) apart from a real mismatch (ZTS200).
        //
        // `AssignCtx` carries the resolver that handles names nested inside
        // compound types. `Response` globals receive their types in
        // `abi_types.zig` before this comparison runs.
        return false;
    }

    /// Whether `source` is the kind of value the name `object` admits: a
    /// record, an array, a tuple, a function, or a union of those. `never` is
    /// the bottom type and passes; a scalar does not.
    ///
    /// An unresolved name passes, which over-accepts an alias like
    /// `type Foo = string` that no resolver knows. That is the same trade
    /// `TypeEnv.isObjectLike` made when it owned this rule, kept deliberately:
    /// a nominal ABI type has no definition in the alias table, and refusing
    /// it here would reject a `Request` from an `object` position.
    fn isObjectLikeIn(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, depth: u8) bool {
        if (depth >= 8) return true;
        const source_tag = self.getTag(source) orelse return false;
        return switch (source_tag) {
            .t_never => true,
            .t_record, .t_array, .t_tuple, .t_function, .t_dict => true,
            .t_ref, .t_generic_app => blk: {
                const resolver = ctx.resolver orelse break :blk source_tag == .t_ref;
                const resolved = resolver.apply(source);
                if (resolved != source) break :blk self.isObjectLikeIn(ctx, resolved, depth + 1);
                break :blk source_tag == .t_ref;
            },
            .t_union => blk: {
                const members = self.getUnionMembers(source);
                if (members.len == 0) break :blk false;
                for (members) |member| {
                    if (!self.isObjectLikeIn(ctx, member, depth)) break :blk false;
                }
                break :blk true;
            },
            // exhaustive: every remaining tag is a scalar, a literal, an
            // absence, or `unknown`. None of them is an object value, and
            // admitting one would make `object` mean nothing at all.
            else => false,
        };
    }

    /// The first unresolved name reachable from `idx`, or null when every leaf
    /// is a resolved type. A caller uses this to report an unresolved name
    /// (ZTS206) rather than a type mismatch (ZTS200) when `isAssignableTo`
    /// answers no.
    pub fn firstUnresolvedName(self: *const TypePool, idx: TypeIndex) ?[]const u8 {
        var depth: usize = 0;
        return self.firstUnresolvedNameIn(idx, &depth);
    }

    fn firstUnresolvedNameIn(self: *const TypePool, idx: TypeIndex, depth: *usize) ?[]const u8 {
        if (idx == null_type_idx) return null;
        if (depth.* >= 64) return null;
        depth.* += 1;
        defer depth.* -= 1;

        const tag = self.getTag(idx) orelse return null;
        switch (tag) {
            .t_ref, .t_generic_param => return self.getRefName(idx),
            .t_array => return self.firstUnresolvedNameIn(self.getArrayElement(idx), depth),
            .t_nullable => return self.firstUnresolvedNameIn(self.getNullableInner(idx), depth),
            .t_dict => {
                if (self.firstUnresolvedNameIn(self.getDictKey(idx), depth)) |name| return name;
                return self.firstUnresolvedNameIn(self.getDictValue(idx), depth);
            },
            .t_record => {
                for (self.getRecordFields(idx)) |field| {
                    if (self.firstUnresolvedNameIn(field.type_idx, depth)) |name| return name;
                }
                return null;
            },
            .t_tuple => {
                for (self.getTupleElements(idx)) |element| {
                    if (self.firstUnresolvedNameIn(element, depth)) |name| return name;
                }
                return null;
            },
            .t_union => {
                for (self.getUnionMembers(idx)) |member| {
                    if (self.firstUnresolvedNameIn(member, depth)) |name| return name;
                }
                return null;
            },
            .t_intersection => {
                for (self.getIntersectionMembers(idx)) |member| {
                    if (self.firstUnresolvedNameIn(member, depth)) |name| return name;
                }
                return null;
            },
            .t_function => {
                const info = self.getFunctionInfo(idx);
                for (info.params) |param| {
                    if (self.firstUnresolvedNameIn(param.type_idx, depth)) |name| return name;
                }
                return self.firstUnresolvedNameIn(info.ret, depth);
            },
            .t_generic_app => {
                const info = self.getGenericAppInfo(idx);
                for (info.args) |arg| {
                    if (self.firstUnresolvedNameIn(arg, depth)) |name| return name;
                }
                return self.getRefName(info.base);
            },
            .t_template_literal => {
                for (self.getTemplateParts(idx)) |part| {
                    if (part.kind == .type_slot) {
                        if (self.firstUnresolvedNameIn(part.type_idx, depth)) |name| return name;
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    fn isRecordAssignable(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        const immutable = self.isResultRecord(target);

        // Every required field in target must exist in source with compatible
        // type. The fields with no parts go first: a member of a union that has
        // another `kind` then fails before the walk enters its other fields.
        for ([_]bool{ false, true }) |with_parts| {
            for (self.getRecordFields(target)) |tgt_f| {
                const src_f = self.lookupRecordField(source, self.getName(tgt_f.name_start, tgt_f.name_len)) orelse {
                    if (!tgt_f.optional) return false;
                    if (self.hasUnknownFields(source) and
                        !self.assignableIn(ctx, self.idx_unknown, tgt_f.type_idx)) return false;
                    continue;
                };
                // An optional source field cannot satisfy a required target
                // field: the source value may legally omit it, so `{ x?: T }`
                // is not assignable to `{ x: T }`. Only the target's
                // optionality was checked before, which silently accepted
                // this unsound case (e.g. Partial<T> assigned to T).
                if (src_f.optional and !tgt_f.optional) return false;
                if (src_f.readonly and !tgt_f.readonly) return false;
                if (self.holdsTypes(tgt_f.type_idx) != with_parts) continue;
                if (!self.assignableIn(ctx, src_f.type_idx, tgt_f.type_idx)) return false;
                // Mutable target fields are invariant so a wider record
                // alias cannot write a value that violates the narrower
                // record's field type. Readonly fields and immutable marked
                // `Result` records stay covariant.
                if (tgt_f.readonly or immutable) continue;
                if (!self.assignableIn(ctx, tgt_f.type_idx, src_f.type_idx)) return false;
            }
        }
        return true;
    }

    fn isIntersectionAssignableToRecord(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        const tgt_fields = self.getRecordFields(target);
        const src_members = self.getIntersectionMembers(source);

        const target_is_result = self.isResultRecord(target);
        for (tgt_fields) |tgt_f| {
            const tgt_name = self.getName(tgt_f.name_start, tgt_f.name_len);
            var match: FieldMatch = .absent;
            for (src_members) |member| {
                match = match.join(self.matchFieldInType(ctx, member, tgt_name, tgt_f.type_idx, tgt_f.optional, tgt_f.readonly or target_is_result, 0));
                if (match == .fits) break;
            }
            switch (match) {
                .fits => {},
                .refused => return false,
                .absent => {
                    if (!tgt_f.optional) return false;
                    if (self.typeHasUnknownFields(ctx, source, 0) and
                        !self.assignableIn(ctx, self.idx_unknown, tgt_f.type_idx)) return false;
                },
            }
        }
        return true;
    }

    /// How the members of an intersection answer for one field of a target
    /// record. One member that fits is enough: the value has every member type.
    /// `refused` is not `absent`: an optional target field may be missing, but
    /// a field that is there must have the type.
    const FieldMatch = enum {
        absent,
        refused,
        fits,

        fn join(a: FieldMatch, b: FieldMatch) FieldMatch {
            return if (@backingInt(a) < @backingInt(b)) b else a;
        }
    };

    /// What a named member of an intersection names. A name that the resolver
    /// does not know stays a name, and a name holds no field.
    fn resolveMember(self: *const TypePool, ctx: *const AssignCtx, member: TypeIndex) TypeIndex {
        const resolver = ctx.resolver orelse return member;
        return if (self.namesType(member)) resolver.apply(member) else member;
    }

    fn typeHasUnknownFields(self: *const TypePool, ctx: *const AssignCtx, source: TypeIndex, depth: u8) bool {
        if (source == null_type_idx or depth > 16) return false;
        const resolved = self.resolveMember(ctx, source);
        if (self.hasUnknownFields(resolved)) return true;
        if (self.getTag(resolved) != .t_intersection) return false;
        for (self.getIntersectionMembers(resolved)) |member| {
            if (self.typeHasUnknownFields(ctx, member, depth + 1)) return true;
        }
        return false;
    }

    fn matchFieldInType(
        self: *const TypePool,
        ctx: *AssignCtx,
        source: TypeIndex,
        target_name: []const u8,
        target_type: TypeIndex,
        target_optional: bool,
        target_covariant: bool,
        depth: u8,
    ) FieldMatch {
        if (depth > 16) return .refused;
        const resolved = self.resolveMember(ctx, source);
        const tag = self.getTag(resolved) orelse return .refused;
        if (tag == .t_intersection) {
            var match: FieldMatch = .absent;
            for (self.getIntersectionMembers(resolved)) |member| {
                match = match.join(self.matchFieldInType(ctx, member, target_name, target_type, target_optional, target_covariant, depth + 1));
                if (match == .fits) break;
            }
            return match;
        }
        // Only a record can show that a field is absent.
        if (tag != .t_record) return .refused;
        for (self.getRecordFields(resolved)) |src_f| {
            const src_name = self.getName(src_f.name_start, src_f.name_len);
            if (std.mem.eql(u8, src_name, target_name)) {
                // An optional source field does not satisfy a required target field.
                if (src_f.optional and !target_optional) return .refused;
                if (src_f.readonly and !target_covariant) return .refused;
                if (!self.assignableIn(ctx, src_f.type_idx, target_type)) return .refused;
                if (!target_covariant and !self.assignableIn(ctx, target_type, src_f.type_idx)) return .refused;
                return .fits;
            }
        }
        return .absent;
    }

    fn isFunctionAssignable(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        const src_info = self.getFunctionInfo(source);
        const tgt_info = self.getFunctionInfo(target);

        // Source can have fewer params (excess target params become optional in the call)
        if (src_info.params.len > tgt_info.params.len) return false;

        // Check parameter types (contravariant)
        for (src_info.params, 0..) |src_p, i| {
            if (i >= tgt_info.params.len) break;
            // Contravariant: target param must be assignable to source param
            if (!self.assignableIn(ctx, tgt_info.params[i].type_idx, src_p.type_idx)) return false;
        }

        // Return type (covariant) - only check if both have known return types
        if (src_info.ret != null_type_idx and tgt_info.ret != null_type_idx) {
            if (!self.assignableIn(ctx, src_info.ret, tgt_info.ret)) return false;
        }

        return true;
    }

    fn isUnionAssignableToUnion(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        // Every member of source must be assignable to at least one member of target
        for (self.getUnionMembers(source)) |src_member| {
            var assignable = false;
            for (self.getUnionMembers(target)) |tgt_member| {
                if (self.assignableIn(ctx, src_member, tgt_member)) {
                    assignable = true;
                    break;
                }
            }
            if (!assignable) return false;
        }
        return true;
    }

    fn isIntersectionAssignableToIntersection(self: *const TypePool, ctx: *AssignCtx, source: TypeIndex, target: TypeIndex) bool {
        // Source A & B is assignable to target X & Y iff for every target member X,
        // at least one source member is assignable to X. This treats the source
        // intersection as a structural witness that satisfies all target obligations.
        for (self.getIntersectionMembers(target)) |tgt_member| {
            var satisfied = false;
            for (self.getIntersectionMembers(source)) |src_member| {
                if (self.assignableIn(ctx, src_member, tgt_member)) {
                    satisfied = true;
                    break;
                }
            }
            if (!satisfied) return false;
        }
        return true;
    }

    fn literalEquals(self: *const TypePool, a: TypeIndex, b: TypeIndex) bool {
        const a_tag = self.getTag(a) orelse return false;
        const b_tag = self.getTag(b) orelse return false;
        if (a_tag != b_tag) return false;

        const a_data = self.getData(a) orelse return false;
        const b_data = self.getData(b) orelse return false;
        return switch (a_tag) {
            .t_literal_string => std.mem.eql(u8, self.getName(a_data.a, @truncate(a_data.b)), self.getName(b_data.a, @truncate(b_data.b))),
            .t_literal_number, .t_literal_bool => a_data.a == b_data.a,
            else => a_data.a == b_data.a and a_data.b == b_data.b,
        };
    }

    // -------------------------------------------------------------------
    // Display
    // -------------------------------------------------------------------

    /// Format a type for diagnostic messages. A type longer than `buf` prints
    /// its first bytes and `...`.
    pub fn formatType(self: *const TypePool, idx: TypeIndex, buf: []u8) []const u8 {
        if (idx == null_type_idx) return "unknown";
        var writer: std.Io.Writer = .fixed(buf);
        self.writeType(idx, &writer) catch {
            const marker = "...";
            if (buf.len < marker.len) return "?";
            const end = @min(writer.end, buf.len - marker.len);
            @memcpy(buf[end..][0..marker.len], marker);
            return buf[0 .. end + marker.len];
        };
        return writer.buffer[0..writer.end];
    }

    /// Writes decoded literal bytes as source text under the closed escape set. `quote` is the
    /// delimiter that the text escapes: `"` for a string literal and a backtick for a template
    /// part. In a template part, a `$` before `{` is escaped too.
    fn writeEscapedLiteral(writer: *std.Io.Writer, bytes: []const u8, quote: u8) !void {
        for (bytes, 0..) |byte, i| switch (byte) {
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...31, 127 => try writer.print("\\x{x:0>2}", .{byte}),
            '$' => {
                const slot_start = quote == '`' and i + 1 < bytes.len and bytes[i + 1] == '{';
                if (slot_start) try writer.writeByte('\\');
                try writer.writeByte('$');
            },
            else => {
                if (byte == quote) try writer.writeByte('\\');
                try writer.writeByte(byte);
            },
        };
    }

    fn writeType(self: *const TypePool, idx: TypeIndex, writer: *std.Io.Writer) !void {
        const tag = self.getTag(idx) orelse {
            try writer.writeAll("unknown");
            return;
        };
        // A brand prints as its declared name. `Request` reading as
        // `{ url: string; method: string; ... }` in a diagnostic tells an
        // author the shape of a type they did not write and hides the one
        // they did - and the name is what they would have to type to fix it.
        const brand = self.nominalName(idx);
        if (brand.len > 0) {
            try writer.writeAll(brand);
            return;
        }
        switch (tag) {
            .t_boolean => try writer.writeAll("boolean"),
            .t_number => try writer.writeAll("number"),
            .t_string => try writer.writeAll("string"),
            .t_bytes => try writer.writeAll("Bytes"),
            .t_null => try writer.writeAll("null"),
            .t_dict => {
                try writer.writeAll("Dict<");
                try self.writeType(self.getDictKey(idx), writer);
                try writer.writeAll(", ");
                try self.writeType(self.getDictValue(idx), writer);
                try writer.writeAll(">");
            },
            .t_undefined => try writer.writeAll("undefined"),
            .t_void => try writer.writeAll("void"),
            .t_never => try writer.writeAll("never"),
            .t_unknown_type => try writer.writeAll("unknown"),
            .t_error => try writer.writeAll("<error>"),
            .t_record => {
                try writer.writeAll("{ ");
                for (self.getRecordFields(idx), 0..) |field, i| {
                    if (i > 0) try writer.writeAll("; ");
                    if (field.readonly) try writer.writeAll("readonly ");
                    try writer.writeAll(self.getName(field.name_start, field.name_len));
                    if (field.optional) try writer.writeByte('?');
                    try writer.writeAll(": ");
                    try self.writeType(field.type_idx, writer);
                }
                try writer.writeAll(" }");
            },
            .t_array => {
                if (self.isReadonlyArray(idx)) try writer.writeAll("readonly ");
                try self.writeType(self.getArrayElement(idx), writer);
                try writer.writeAll("[]");
            },
            .t_function => {
                const info = self.getFunctionInfo(idx);
                try writer.writeByte('(');
                for (info.params, 0..) |p, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.writeAll(self.getName(p.name_start, p.name_len));
                    try writer.writeAll(": ");
                    try self.writeType(p.type_idx, writer);
                }
                try writer.writeAll(") => ");
                if (info.ret != null_type_idx) {
                    try self.writeType(info.ret, writer);
                } else {
                    try writer.writeAll("void");
                }
            },
            .t_union => {
                for (self.getUnionMembers(idx), 0..) |member, i| {
                    if (i > 0) try writer.writeAll(" | ");
                    try self.writeType(member, writer);
                }
            },
            .t_intersection => {
                for (self.getIntersectionMembers(idx), 0..) |member, i| {
                    if (i > 0) try writer.writeAll(" & ");
                    try self.writeType(member, writer);
                }
            },
            .t_nullable => {
                // The node is `T | undefined`. It printed as `T | null` while
                // no source program could write either value, and the first
                // `null` diagnostic to name it read "type 'null' is not
                // assignable to type 'string | null'".
                try self.writeType(self.getNullableInner(idx), writer);
                try writer.writeAll(" | undefined");
            },
            .t_ref, .t_generic_param => {
                const name = self.getRefName(idx);
                try writer.writeAll(name[0 .. std.mem.findScalar(u8, name, '#') orelse name.len]);
            },
            .t_literal_string => {
                const data = self.getData(idx) orelse return;
                try writer.writeByte('"');
                try writeEscapedLiteral(writer, self.getName(data.a, @intCast(data.b)), '"');
                try writer.writeByte('"');
            },
            .t_literal_number => {
                const data = self.getData(idx) orelse return;
                const val: i16 = @bitCast(data.a);
                try writer.print("{d}", .{val});
            },
            .t_literal_bool => {
                const data = self.getData(idx) orelse return;
                try writer.writeAll(if (data.a == 1) "true" else "false");
            },
            .t_tuple => {
                const data = self.getData(idx) orelse return;
                try writer.writeByte('[');
                const start = data.a;
                const count = data.b;
                var i: u16 = 0;
                while (i < count) : (i += 1) {
                    if (i > 0) try writer.writeAll(", ");
                    if (start + i < self.members.items.len) {
                        try self.writeType(self.members.items[start + i], writer);
                    }
                }
                try writer.writeByte(']');
            },
            .t_template_literal => {
                try writer.writeByte('`');
                for (self.getTemplateParts(idx)) |part| {
                    if (part.kind == .literal) {
                        try writeEscapedLiteral(writer, self.getName(part.name_start, part.name_len), '`');
                    } else {
                        try writer.writeAll("${");
                        try self.writeType(part.type_idx, writer);
                        try writer.writeByte('}');
                    }
                }
                try writer.writeByte('`');
            },
            .t_generic_app => {
                const info = self.getGenericAppInfo(idx);
                try self.writeType(info.base, writer);
                try writer.writeByte('<');
                for (info.args, 0..) |arg, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try self.writeType(arg, writer);
                }
                try writer.writeByte('>');
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "equal literal types share one node and distinct ones do not" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const one = pool.addLiteralNumber(allocator, 1);
    try std.testing.expectEqual(one, pool.addLiteralNumber(allocator, 1));
    try std.testing.expect(one != pool.addLiteralNumber(allocator, -1));
    const yes = pool.addLiteralBool(allocator, true);
    try std.testing.expectEqual(yes, pool.addLiteralBool(allocator, true));
    try std.testing.expect(yes != pool.addLiteralBool(allocator, false));
    const get = pool.addLiteralString(allocator, "GET");
    try std.testing.expectEqual(get, pool.addLiteralString(allocator, "GET"));
    try std.testing.expect(get != pool.addLiteralString(allocator, "POST"));
    try std.testing.expect(one != pool.addLiteralNumber(allocator, 2));
    const before = pool.nodes.items.len;
    for (0..1000) |_| _ = pool.addLiteralString(allocator, "GET");
    try std.testing.expectEqual(before, pool.nodes.items.len);
}

test "TypePool primitives" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try std.testing.expect(pool.idx_boolean != null_type_idx);
    try std.testing.expect(pool.idx_number != null_type_idx);
    try std.testing.expect(pool.idx_string != null_type_idx);
    try std.testing.expectEqual(TypeTag.t_boolean, pool.getTag(pool.idx_boolean).?);
    try std.testing.expectEqual(TypeTag.t_number, pool.getTag(pool.idx_number).?);
}

test "parseTypeText consumes the complete signature" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try std.testing.expectEqual(pool.idx_boolean, parseTypeText(&pool, allocator, " \tboolean\r\n"));
    for ([_][]const u8{ "boolean junk", "string[] trailing", "{ ok: boolean } extra" }) |source| {
        try std.testing.expectEqual(null_type_idx, parseTypeText(&pool, allocator, source));
    }
}

test "TypePool records primitive initialization allocation failure" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var pool = TypePool.init(failing.allocator());
    defer pool.deinit(failing.allocator());

    try std.testing.expectError(error.OutOfMemory, pool.ensureHealthy());
}

test "TypePool records constructor allocation failure separately from missing type" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const idx = pool.addRecord(failing.allocator(), &.{.{
        .name_start = 0,
        .name_len = 0,
        .type_idx = pool.idx_string,
        .optional = false,
    }});

    try std.testing.expectEqual(null_type_idx, idx);
    try std.testing.expectError(error.OutOfMemory, pool.ensureHealthy());
}

test "TypePool records type parser scratch allocation failure" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const idx = parseTypeText(&pool, failing.allocator(), "string | number");

    try std.testing.expectEqual(null_type_idx, idx);
    try std.testing.expectError(error.OutOfMemory, pool.ensureHealthy());
}

test "TypePool records name storage allocation failure" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const name = pool.addName(failing.allocator(), "field");

    try std.testing.expectEqual(@as(u8, 0), name.len);
    try std.testing.expectError(error.OutOfMemory, pool.ensureHealthy());
}

test "TypePool semantic absence does not poison the pool" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try std.testing.expectEqual(null_type_idx, parseTypeText(&pool, allocator, ""));
    try pool.ensureHealthy();
}

test "TypePool record" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const n1 = pool.addName(allocator, "x");
    const n2 = pool.addName(allocator, "y");
    const rec = pool.addRecord(allocator, &.{
        .{ .name_start = n1.start, .name_len = n1.len, .type_idx = pool.idx_number, .optional = false },
        .{ .name_start = n2.start, .name_len = n2.len, .type_idx = pool.idx_string, .optional = true },
    });

    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(rec).?);
    const fields = pool.getRecordFields(rec);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("x", pool.getName(fields[0].name_start, fields[0].name_len));
    try std.testing.expect(!fields[0].optional);
    try std.testing.expect(fields[1].optional);
}

test "TypePool union" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const u = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_number });
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(u).?);
    const members = pool.getUnionMembers(u);
    try std.testing.expectEqual(@as(usize, 2), members.len);
}

test "TypePool single member union flattens" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const u = pool.addUnion(allocator, &.{pool.idx_string});
    try std.testing.expectEqual(pool.idx_string, u);
}

test "addUnion preserves a sole union member" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const inner = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_number });
    const outer = pool.addUnion(allocator, &.{inner});

    try std.testing.expectEqual(inner, outer);
}

test "addUnion flattens nested unions" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const string_or_number = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_number });
    const nested = pool.addUnion(allocator, &.{ string_or_number, pool.idx_boolean });
    const direct = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_number, pool.idx_boolean });

    try std.testing.expectEqualSlices(TypeIndex, pool.getUnionMembers(direct), pool.getUnionMembers(nested));
    try std.testing.expect(pool.isAssignableTo(nested, direct));
    try std.testing.expect(pool.isAssignableTo(direct, nested));
}

test "addUnion collapses duplicate members" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_string });
    try std.testing.expectEqual(pool.idx_string, idx);
}

test "addUnion preserves exact string literal order and mixed normalization" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const beta = pool.addLiteralString(allocator, "beta");
    const alpha = pool.addLiteralString(allocator, "alpha");
    const gamma = pool.addLiteralString(allocator, "gamma");
    const literals = pool.addUnion(allocator, &.{ beta, alpha, beta, gamma, alpha });

    try std.testing.expectEqualSlices(TypeIndex, &.{ beta, alpha, gamma }, pool.getUnionMembers(literals));
    try std.testing.expectEqual(pool.idx_string, pool.addUnion(allocator, &.{ beta, pool.idx_string, alpha }));
}

test "addUnion records string literal dedup allocation failure" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const alpha = pool.addLiteralString(allocator, "alpha");
    const beta = pool.addLiteralString(allocator, "beta");
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });

    try std.testing.expectEqual(null_type_idx, pool.addUnion(failing.allocator(), &.{ alpha, beta }));
    try std.testing.expectError(error.OutOfMemory, pool.ensureHealthy());
}

test "addUnion overflow fallback keeps every flattened member" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var distinct: [17]TypeIndex = undefined;
    for (&distinct, 0..) |*member, i| {
        member.* = pool.addLiteralNumber(allocator, @intCast(i));
    }

    const first_sixteen = pool.addUnion(allocator, distinct[0..16]);
    const wide = pool.addUnion(allocator, &.{ first_sixteen, distinct[16] });
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(wide).?);
    try std.testing.expectEqualSlices(TypeIndex, distinct[0..], pool.getUnionMembers(wide));
}

test "addUnion dedups a wide input by canonical key" {
    // A union too wide for a fixed dedup buffer must not keep duplicates.
    // Normalizing on the heap has no such buffer, so the duplicates are gone by
    // construction and nothing is dropped that was not already there.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var distinct: [17]TypeIndex = undefined;
    for (&distinct, 0..) |*member, i| {
        member.* = pool.addLiteralNumber(allocator, @intCast(i));
    }

    const wide_members = try allocator.alloc(TypeIndex, std.math.maxInt(u16));
    defer allocator.free(wide_members);
    for (wide_members, 0..) |*member, i| {
        member.* = distinct[i % distinct.len];
    }

    const wide = pool.addUnion(allocator, wide_members);
    try std.testing.expectEqual(@as(usize, distinct.len), pool.getUnionMembers(wide).len);
    // Every distinct literal survived; only the repeats went.
    for (distinct) |member| {
        try std.testing.expect(std.mem.findScalar(TypeIndex, pool.getUnionMembers(wide), member) != null);
    }

    // Two separately built literals of the same value are one member now, which
    // index equality could not see.
    const seven_again = pool.addLiteralNumber(allocator, 7);
    const still_wide = pool.addUnion(allocator, &.{ wide, seven_again });
    try std.testing.expectEqual(@as(usize, distinct.len), pool.getUnionMembers(still_wide).len);
}

test "addUnion keeps one of each equal record in a wide input" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Seventeen distinct records, each written twice.
    const names = "abcdefghijklmnopq";
    var written: [2 * names.len]TypeIndex = undefined;
    for (&written, 0..) |*member, i| {
        const name = pool.addName(allocator, names[i % names.len ..][0..1]);
        member.* = pool.addRecord(allocator, &.{
            .{ .name_start = name.start, .name_len = name.len, .type_idx = pool.idx_number, .optional = false },
        });
    }

    const wide = pool.addUnion(allocator, &written);
    try std.testing.expectEqualSlices(TypeIndex, written[0..names.len], pool.getUnionMembers(wide));
}

test "addUnion applies capacity guard after normalizing" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Push the shared members arena past what a u16 start offset can address,
    // so the guard has something to catch.
    try pool.members.resize(allocator, @as(usize, std.math.maxInt(u16)) + 1);

    const overflow = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_boolean });
    try std.testing.expectEqual(null_type_idx, overflow);
    try std.testing.expectError(error.TypePoolCapacityExceeded, pool.ensureHealthy());
}

test "isAssignableTo basics" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Same type
    try std.testing.expect(pool.isAssignableTo(pool.idx_number, pool.idx_number));
    // Different primitive
    try std.testing.expect(!pool.isAssignableTo(pool.idx_number, pool.idx_string));
    // never assignable to anything
    try std.testing.expect(pool.isAssignableTo(pool.idx_never, pool.idx_string));
    // unknown target accepts anything
    try std.testing.expect(pool.isAssignableTo(pool.idx_number, pool.idx_unknown));
}

test "isAssignableTo literal to base" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const lit_get = pool.addLiteralString(allocator, "GET");
    try std.testing.expect(pool.isAssignableTo(lit_get, pool.idx_string));
    try std.testing.expect(!pool.isAssignableTo(lit_get, pool.idx_number));

    const lit_200 = pool.addLiteralNumber(allocator, 200);
    try std.testing.expect(pool.isAssignableTo(lit_200, pool.idx_number));
    try std.testing.expect(!pool.isAssignableTo(lit_200, pool.idx_string));
}

test "isAssignableTo record structural" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const nx = pool.addName(allocator, "x");
    const ny = pool.addName(allocator, "y");

    // source: { x: number, y: string }
    const src = pool.addRecord(allocator, &.{
        .{ .name_start = nx.start, .name_len = nx.len, .type_idx = pool.idx_number, .optional = false },
        .{ .name_start = ny.start, .name_len = ny.len, .type_idx = pool.idx_string, .optional = false },
    });

    // target: { x: number } (subset - should be assignable)
    const nx2 = pool.addName(allocator, "x");
    const tgt = pool.addRecord(allocator, &.{
        .{ .name_start = nx2.start, .name_len = nx2.len, .type_idx = pool.idx_number, .optional = false },
    });

    try std.testing.expect(pool.isAssignableTo(src, tgt));
    try std.testing.expect(!pool.isAssignableTo(tgt, src)); // missing required field y
}

test "isAssignableTo tuple literal to array target" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const text = pool.addName(allocator, "text");
    const done = pool.addName(allocator, "done");
    const todo = pool.addRecord(allocator, &.{
        .{ .name_start = text.start, .name_len = text.len, .type_idx = pool.idx_string, .optional = false },
        .{ .name_start = done.start, .name_len = done.len, .type_idx = pool.idx_boolean, .optional = false },
    });

    const text_a = pool.addName(allocator, "text");
    const done_a = pool.addName(allocator, "done");
    const item_a = pool.addRecord(allocator, &.{
        .{ .name_start = text_a.start, .name_len = text_a.len, .type_idx = pool.addLiteralString(allocator, "Learn Zig"), .optional = false },
        .{ .name_start = done_a.start, .name_len = done_a.len, .type_idx = pool.addLiteralBool(allocator, true), .optional = false },
    });

    const text_b = pool.addName(allocator, "text");
    const done_b = pool.addName(allocator, "done");
    const item_b = pool.addRecord(allocator, &.{
        .{ .name_start = text_b.start, .name_len = text_b.len, .type_idx = pool.addLiteralString(allocator, "Deploy"), .optional = false },
        .{ .name_start = done_b.start, .name_len = done_b.len, .type_idx = pool.addLiteralBool(allocator, false), .optional = false },
    });

    const readonly_todo = pool.addRecord(allocator, &.{
        .{ .name_start = text.start, .name_len = text.len, .type_idx = pool.idx_string, .optional = false, .readonly = true },
        .{ .name_start = done.start, .name_len = done.len, .type_idx = pool.idx_boolean, .optional = false, .readonly = true },
    });

    const tuple = pool.addTuple(allocator, &.{ item_a, item_b });
    const array = pool.addArray(allocator, todo);
    const readonly_array = pool.addReadonlyArray(allocator, todo);
    const deep_readonly_array = pool.addReadonlyArray(allocator, readonly_todo);
    try std.testing.expect(!pool.isAssignableTo(tuple, array));
    try std.testing.expect(!pool.isAssignableTo(tuple, readonly_array));
    try std.testing.expect(pool.isAssignableTo(tuple, deep_readonly_array));
}

test "isAssignableTo nullable" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // `t_nullable` is `T | undefined`, not `T | null`. The comments here read
    // the other way until phase 3, which is the misreading spec 5.3 forbids.
    const optional_str = pool.addNullable(allocator, pool.idx_string);
    // string is assignable to string | undefined
    try std.testing.expect(pool.isAssignableTo(pool.idx_string, optional_str));
    // undefined is assignable to string | undefined
    try std.testing.expect(pool.isAssignableTo(pool.idx_undefined, optional_str));
    // null is not: the type does not name it
    try std.testing.expect(!pool.isAssignableTo(pool.idx_null, optional_str));
    // string | undefined is NOT assignable to string (might be absent)
    try std.testing.expect(!pool.isAssignableTo(optional_str, pool.idx_string));
}

test "isAssignableTo a union with an undefined member reaches a nullable target" {
    // The type of a `match` that may fall through is the union of its arm types
    // and `undefined`. Judged member by member against `string`, its `undefined`
    // member was refused, so a partial match could not be bound to the optional
    // type it is.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const optional_str = pool.addNullable(allocator, pool.idx_string);
    const one = pool.addLiteralString(allocator, "one");
    const two = pool.addLiteralString(allocator, "two");
    const partial = pool.addUnion(allocator, &.{ one, two, pool.idx_undefined });
    try std.testing.expect(pool.isAssignableTo(partial, optional_str));
    // The nullable does not name `null`, and the inner type still decides.
    const with_null = pool.addUnion(allocator, &.{ one, pool.idx_null });
    try std.testing.expect(!pool.isAssignableTo(with_null, optional_str));
    const with_number = pool.addUnion(allocator, &.{ pool.idx_number, pool.idx_undefined });
    try std.testing.expect(!pool.isAssignableTo(with_number, optional_str));
    // And a union with an undefined member is still not a plain `string`.
    try std.testing.expect(!pool.isAssignableTo(partial, pool.idx_string));
}

test "isAssignableTo union" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const str_or_num = pool.addUnion(allocator, &.{ pool.idx_string, pool.idx_number });
    // string is assignable to string | number
    try std.testing.expect(pool.isAssignableTo(pool.idx_string, str_or_num));
    // boolean is NOT assignable to string | number
    try std.testing.expect(!pool.isAssignableTo(pool.idx_boolean, str_or_num));
}

test "parseTypeText primitives" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try std.testing.expectEqual(pool.idx_number, parseTypeText(&pool, allocator, "number"));
    try std.testing.expectEqual(pool.idx_string, parseTypeText(&pool, allocator, "string"));
    try std.testing.expectEqual(pool.idx_boolean, parseTypeText(&pool, allocator, "boolean"));
    try std.testing.expectEqual(pool.idx_null, parseTypeText(&pool, allocator, "null"));
}

test "Dict resolves, prints, and keys structurally" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const a = parseTypeText(&pool, allocator, "Dict<string, number>");
    try std.testing.expectEqual(TypeTag.t_dict, pool.getTag(a).?);
    try std.testing.expectEqual(pool.idx_string, pool.getDictKey(a));
    try std.testing.expectEqual(pool.idx_number, pool.getDictValue(a));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Dict<string, number>", pool.formatType(a, &buf));

    // Two independently built dicts of the same shape are one type.
    const b = parseTypeText(&pool, allocator, "Dict<string, number>");
    try std.testing.expect(a != b);
    try std.testing.expect(pool.isAssignableTo(a, b));
    try std.testing.expect(pool.isAssignableTo(b, a));
}

test "a Dict is invariant in its key and covariant in its value" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const string_number = parseTypeText(&pool, allocator, "Dict<string, number>");
    const number_number = parseTypeText(&pool, allocator, "Dict<number, number>");
    const string_literal = pool.addDict(allocator, pool.idx_string, pool.addLiteralString(allocator, "a"));
    const string_string = parseTypeText(&pool, allocator, "Dict<string, string>");

    // The key decides which lookups can be satisfied, so neither direction.
    try std.testing.expect(!pool.isAssignableTo(string_number, number_number));
    try std.testing.expect(!pool.isAssignableTo(number_number, string_number));

    // The value is only ever read out, so widening it is sound and narrowing
    // it is not.
    try std.testing.expect(pool.isAssignableTo(string_literal, string_string));
    try std.testing.expect(!pool.isAssignableTo(string_string, string_literal));
}

test "a Dict with a never key is assignable to every Dict type" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const empty = pool.addDict(allocator, pool.idx_never, pool.idx_never);
    const string_number = parseTypeText(&pool, allocator, "Dict<string, number>");
    const number_string = parseTypeText(&pool, allocator, "Dict<number, string>");

    try std.testing.expect(pool.isAssignableTo(empty, string_number));
    try std.testing.expect(pool.isAssignableTo(empty, number_string));
    // A Dict that holds entries does not reach an empty Dict type.
    try std.testing.expect(!pool.isAssignableTo(string_number, empty));
}

test "a Dict is assignable to a Dict whose key is unknown when the value is assignable" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const string_number = parseTypeText(&pool, allocator, "Dict<string, number>");
    const unknown_unknown = parseTypeText(&pool, allocator, "Dict<unknown, unknown>");
    const unknown_string = parseTypeText(&pool, allocator, "Dict<unknown, string>");

    try std.testing.expect(pool.isAssignableTo(string_number, unknown_unknown));
    try std.testing.expect(!pool.isAssignableTo(string_number, unknown_string));
    // The wide key is not assignable back to a narrow one.
    try std.testing.expect(!pool.isAssignableTo(unknown_unknown, string_number));
}

test "a Dict of string keys is still not assignable to a Dict of number keys" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const string_number = parseTypeText(&pool, allocator, "Dict<string, number>");
    const number_number = parseTypeText(&pool, allocator, "Dict<number, number>");

    try std.testing.expect(!pool.isAssignableTo(string_number, number_number));
}

test "an optional value is assignable to a union that holds the value type and undefined" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const optional_string = parseTypeText(&pool, allocator, "string | undefined");
    const with_both = parseTypeText(&pool, allocator, "string | number | undefined");
    const without_undefined = parseTypeText(&pool, allocator, "string | number");
    const without_string = parseTypeText(&pool, allocator, "boolean | number | undefined");

    try std.testing.expect(pool.isAssignableTo(optional_string, with_both));
    try std.testing.expect(!pool.isAssignableTo(optional_string, without_undefined));
    try std.testing.expect(!pool.isAssignableTo(optional_string, without_string));
}

test "null is admitted only where the type names it" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const string_or_null = parseTypeText(&pool, allocator, "string | null");
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(string_or_null).?);
    try std.testing.expect(pool.isAssignableTo(pool.idx_null, string_or_null));

    // `string | undefined` parses to the nullable wrapper, which is exactly
    // `T | undefined`. Spec 5.3 keeps `null` out of it.
    const string_or_undefined = parseTypeText(&pool, allocator, "string | undefined");
    try std.testing.expectEqual(TypeTag.t_nullable, pool.getTag(string_or_undefined).?);
    try std.testing.expect(!pool.isAssignableTo(pool.idx_null, string_or_undefined));
    try std.testing.expect(pool.isAssignableTo(pool.idx_undefined, string_or_undefined));

    try std.testing.expect(!pool.isAssignableTo(pool.idx_null, pool.idx_string));
    try std.testing.expect(pool.isAssignableTo(pool.idx_null, pool.idx_unknown));
    try std.testing.expect(!pool.isAssignableTo(pool.idx_string, pool.idx_null));
}

test "parseTypeText union" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "string | number");
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(idx).?);
    const members = pool.getUnionMembers(idx);
    try std.testing.expectEqual(@as(usize, 2), members.len);
}

test "parseTypeText optional" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "string | undefined");
    try std.testing.expectEqual(TypeTag.t_nullable, pool.getTag(idx).?);
    try std.testing.expectEqual(pool.idx_string, pool.getNullableInner(idx));
}

test "parseTypeText record" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "{ ok: boolean; value: string }");
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(idx).?);
    const fields = pool.getRecordFields(idx);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("ok", pool.getName(fields[0].name_start, fields[0].name_len));
    try std.testing.expectEqualStrings("value", pool.getName(fields[1].name_start, fields[1].name_len));
}

test "parseTypeText function" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "(key: string) => boolean");
    try std.testing.expectEqual(TypeTag.t_function, pool.getTag(idx).?);
}

test "parseTypeText array" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "number[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(idx).?);
    try std.testing.expectEqual(pool.idx_number, pool.getArrayElement(idx));
}

test "parseTypeText applies the array suffix to every element form" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // The suffix was applied in `resolveIdentType` only, so `number[]` and
    // `User[]` were arrays while every other element form silently dropped the
    // `[]` and resolved to the element. A declared `{ name: string }[]` became
    // `{ name: string }`, which refused the array it was initialized with and
    // then refused `.length` on it.
    const record = parseTypeText(&pool, allocator, "{ name: string }[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(record).?);
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(pool.getArrayElement(record)).?);

    const paren = parseTypeText(&pool, allocator, "(string | number)[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(paren).?);
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(pool.getArrayElement(paren)).?);

    // A parenthesised group whose body does not start with an identifier used
    // to resolve to nothing at all, so this covers the grouping fix as well as
    // the suffix.
    const fn_paren = parseTypeText(&pool, allocator, "(() => string)");
    try std.testing.expectEqual(TypeTag.t_function, pool.getTag(fn_paren).?);

    const func = parseTypeText(&pool, allocator, "(() => string)[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(func).?);
    try std.testing.expectEqual(TypeTag.t_function, pool.getTag(pool.getArrayElement(func)).?);

    const grouped_literals = parseTypeText(&pool, allocator, "(\"a\" | \"b\")[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(grouped_literals).?);
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(pool.getArrayElement(grouped_literals)).?);

    const literal = parseTypeText(&pool, allocator, "\"GET\"[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(literal).?);
    try std.testing.expectEqual(TypeTag.t_literal_string, pool.getTag(pool.getArrayElement(literal)).?);

    const tuple = parseTypeText(&pool, allocator, "[string, number][]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(tuple).?);
    try std.testing.expectEqual(TypeTag.t_tuple, pool.getTag(pool.getArrayElement(tuple)).?);

    // Nesting still stacks, and a bare element form is untouched.
    const nested = parseTypeText(&pool, allocator, "{ name: string }[][]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(nested).?);
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(pool.getArrayElement(nested)).?);

    const bare = parseTypeText(&pool, allocator, "{ name: string }");
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(bare).?);

    const bare_tuple = parseTypeText(&pool, allocator, "[string, number]");
    try std.testing.expectEqual(TypeTag.t_tuple, pool.getTag(bare_tuple).?);
}

test "parseTypeText string literal" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "\"GET\"");
    try std.testing.expectEqual(TypeTag.t_literal_string, pool.getTag(idx).?);
}

test "parseTypeText named ref" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "Response");
    try std.testing.expectEqual(TypeTag.t_ref, pool.getTag(idx).?);
    try std.testing.expectEqualStrings("Response", pool.getRefName(idx));
}

test "formatType" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("number", pool.formatType(pool.idx_number, &buf));
    try std.testing.expectEqualStrings("boolean", pool.formatType(pool.idx_boolean, &buf));
    try std.testing.expectEqualStrings("unknown", pool.formatType(null_type_idx, &buf));
}

test "formatType writes a template part under the closed escape set" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var buf: [256]u8 = undefined;
    const template = parseTypeText(&pool, allocator, "`a\\x0a\\`b\\${c}\"${string}`");
    try std.testing.expectEqualStrings("`a\\n\\`b\\${c}\"${string}`", pool.formatType(template, &buf));
}

test "formatType writes a string literal under the closed escape set" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var buf: [256]u8 = undefined;
    const literal = pool.addLiteralString(allocator, "a\\b\"c\n\r\t\x01\x1f\x7f\xc3\xa9");
    try std.testing.expectEqualStrings("\"a\\\\b\\\"c\\n\\r\\t\\x01\\x1f\\x7f\xc3\xa9\"", pool.formatType(literal, &buf));
}

test "TypePool instantiate generic" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // type Result<T> = { ok: boolean; value: T }
    const t_param = pool.addGenericParam(allocator, "T");
    const ok_name = pool.addName(allocator, "ok");
    const val_name = pool.addName(allocator, "value");
    const result_type = pool.addRecord(allocator, &.{
        .{ .name_start = ok_name.start, .name_len = ok_name.len, .type_idx = pool.idx_boolean, .optional = false },
        .{ .name_start = val_name.start, .name_len = val_name.len, .type_idx = t_param, .optional = false },
    });

    // Instantiate Result<string>
    const instantiated = pool.instantiate(
        allocator,
        result_type,
        &.{"T"},
        &.{pool.idx_string},
        0,
    );

    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(instantiated).?);
    const fields = pool.getRecordFields(instantiated);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    // "ok" field should still be boolean
    try std.testing.expectEqual(pool.idx_boolean, fields[0].type_idx);
    // "value" field should now be string (was T)
    try std.testing.expectEqual(pool.idx_string, fields[1].type_idx);
}

test "findUnionMemberByDiscriminant matches correct member" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Build { kind: "ok", value: string }
    const kind_ok = pool.addLiteralString(allocator, "ok");
    const ok_member = pool.addRecord(allocator, &.{
        .{ .name_start = blk: {
            const n = pool.addName(allocator, "kind");
            break :blk n.start;
        }, .name_len = 4, .type_idx = kind_ok, .optional = false },
        .{ .name_start = blk: {
            const n = pool.addName(allocator, "value");
            break :blk n.start;
        }, .name_len = 5, .type_idx = pool.idx_string, .optional = false },
    });

    // Build { kind: "err", error: string }
    const kind_err = pool.addLiteralString(allocator, "err");
    const err_member = pool.addRecord(allocator, &.{
        .{ .name_start = blk: {
            const n = pool.addName(allocator, "kind");
            break :blk n.start;
        }, .name_len = 4, .type_idx = kind_err, .optional = false },
        .{ .name_start = blk: {
            const n = pool.addName(allocator, "error");
            break :blk n.start;
        }, .name_len = 5, .type_idx = pool.idx_string, .optional = false },
    });

    // Build union
    const union_type = pool.addUnion(allocator, &.{ ok_member, err_member });

    // Find by discriminant
    try std.testing.expectEqual(ok_member, pool.findUnionMemberByDiscriminant(union_type, "kind", "ok").?);
    try std.testing.expectEqual(err_member, pool.findUnionMemberByDiscriminant(union_type, "kind", "err").?);
    try std.testing.expect(pool.findUnionMemberByDiscriminant(union_type, "kind", "unknown") == null);
    try std.testing.expect(pool.findUnionMemberByDiscriminant(union_type, "type", "ok") == null);

    // Exclude member
    const excluded = pool.excludeUnionMember(allocator, union_type, ok_member);
    try std.testing.expectEqual(err_member, excluded);
}

test "parseTypeText parses readonly record fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "{ readonly port: number; host: string }");
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(idx).?);
    const fields = pool.getRecordFields(idx);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    // port should be readonly
    try std.testing.expectEqualStrings("port", pool.getName(fields[0].name_start, fields[0].name_len));
    try std.testing.expect(fields[0].readonly);
    try std.testing.expectEqual(pool.idx_number, fields[0].type_idx);
    // host should not be readonly
    try std.testing.expectEqualStrings("host", pool.getName(fields[1].name_start, fields[1].name_len));
    try std.testing.expect(!fields[1].readonly);
    try std.testing.expectEqual(pool.idx_string, fields[1].type_idx);
}

test "makeReadonly marks all fields readonly" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "{ port: number; host: string }");
    const ro = pool.makeReadonly(allocator, idx);
    const fields = pool.getRecordFields(ro);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(fields[0].readonly);
    try std.testing.expect(fields[1].readonly);
}

test "makePartial marks all fields optional" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "{ id: number; name: string }");
    const partial = pool.makePartial(allocator, idx);
    const fields = pool.getRecordFields(partial);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(fields[0].optional);
    try std.testing.expect(fields[1].optional);
}

test "makeRequired clears optional on all fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "{ id?: number; name?: string }");
    const required = pool.makeRequired(allocator, idx);
    const fields = pool.getRecordFields(required);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(!fields[0].optional);
    try std.testing.expect(!fields[1].optional);
}

test "pickFields keeps only the named fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const rec = parseTypeText(&pool, allocator, "{ id: number; name: string; age: number }");
    const keys = parseTypeText(&pool, allocator, "\"id\" | \"name\"");
    const picked = pool.pickFields(allocator, rec, keys);
    const fields = pool.getRecordFields(picked);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(pool.lookupRecordField(picked, "id") != null);
    try std.testing.expect(pool.lookupRecordField(picked, "name") != null);
    try std.testing.expect(pool.lookupRecordField(picked, "age") == null);
}

test "pickFields with a single string-literal key" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const rec = parseTypeText(&pool, allocator, "{ id: number; name: string }");
    const keys = parseTypeText(&pool, allocator, "\"id\"");
    const picked = pool.pickFields(allocator, rec, keys);
    const fields = pool.getRecordFields(picked);
    try std.testing.expectEqual(@as(usize, 1), fields.len);
    try std.testing.expect(pool.lookupRecordField(picked, "id") != null);
    try std.testing.expect(pool.lookupRecordField(picked, "name") == null);
}

test "omitFields drops the named fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const rec = parseTypeText(&pool, allocator, "{ id: number; name: string; age: number }");
    const keys = parseTypeText(&pool, allocator, "\"age\"");
    const omitted = pool.omitFields(allocator, rec, keys);
    const fields = pool.getRecordFields(omitted);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expect(pool.lookupRecordField(omitted, "id") != null);
    try std.testing.expect(pool.lookupRecordField(omitted, "name") != null);
    try std.testing.expect(pool.lookupRecordField(omitted, "age") == null);
}

test "parseTypeText template literal type" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "`/api/${string}`");
    try std.testing.expectEqual(TypeTag.t_template_literal, pool.getTag(idx).?);
    const parts = pool.getTemplateParts(idx);
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(.literal, parts[0].kind);
    try std.testing.expectEqualStrings("/api/", pool.getName(parts[0].name_start, parts[0].name_len));
    try std.testing.expectEqual(.type_slot, parts[1].kind);
    try std.testing.expectEqual(pool.idx_string, parts[1].type_idx);
}

test "matchesTemplateLiteral matches correctly" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const template = parseTypeText(&pool, allocator, "`/api/${string}`");
    const good = pool.addLiteralString(allocator, "/api/users");
    const bad = pool.addLiteralString(allocator, "/other");

    try std.testing.expect(pool.matchesTemplateLiteral(good, template));
    try std.testing.expect(!pool.matchesTemplateLiteral(bad, template));
}

test "template literal type assignability" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const template = parseTypeText(&pool, allocator, "`/api/${string}`");
    const good = pool.addLiteralString(allocator, "/api/users");
    const bad = pool.addLiteralString(allocator, "/other");

    try std.testing.expect(pool.isAssignableTo(good, template));
    try std.testing.expect(!pool.isAssignableTo(bad, template));
}

test "addIntersection flattens single member" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = pool.addIntersection(allocator, &.{pool.idx_string});
    try std.testing.expectEqual(pool.idx_string, idx);
}

test "addIntersection drops duplicate members" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // string & string & number canonicalises to string & number
    const idx = pool.addIntersection(allocator, &.{ pool.idx_string, pool.idx_string, pool.idx_number });
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(idx).?);
    const members = pool.getIntersectionMembers(idx);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(pool.idx_string, members[0]);
    try std.testing.expectEqual(pool.idx_number, members[1]);
}

test "parseTypeText intersection two members" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "string & number");
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(idx).?);
    const members = pool.getIntersectionMembers(idx);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(pool.idx_string, members[0]);
    try std.testing.expectEqual(pool.idx_number, members[1]);
}

test "parseTypeText intersection three members" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const idx = parseTypeText(&pool, allocator, "string & number & boolean");
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 3), pool.getIntersectionMembers(idx).len);
}

test "parseTypeText intersection binds tighter than union" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // `string | number & boolean` parses as `string | (number & boolean)`
    const idx = parseTypeText(&pool, allocator, "string | number & boolean");
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(idx).?);
    const members = pool.getUnionMembers(idx);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(pool.idx_string, members[0]);
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(members[1]).?);
}

test "parseTypeText leading-pipe union" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Multi-line union style: leading `|` is permitted before the first member.
    const idx = parseTypeText(&pool, allocator, "| \"a\" | \"b\" | \"c\"");
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 3), pool.getUnionMembers(idx).len);
}

test "parseTypeText leading-amp intersection" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Multi-line intersection style: leading `&` is permitted before the first member.
    const idx = parseTypeText(&pool, allocator, "& string & number");
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 2), pool.getIntersectionMembers(idx).len);
}

test "instantiate substitutes generic params inside intersection" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const tagged_brand = pool.addRecord(allocator, &.{
        .{
            .name_start = pool.addName(allocator, "__tag").start,
            .name_len = pool.addName(allocator, "__tag").len,
            .type_idx = pool.addLiteralString(allocator, "x"),
            .optional = false,
        },
    });
    // body: T & { __tag: "x" }
    const body = pool.addIntersection(allocator, &.{ t_param, tagged_brand });
    const param_names: [1][]const u8 = .{"T"};
    const param_types: [1]TypeIndex = .{pool.idx_string};

    const instantiated = pool.instantiate(allocator, body, &param_names, &param_types, 0);
    try std.testing.expectEqual(TypeTag.t_intersection, pool.getTag(instantiated).?);
    const members = pool.getIntersectionMembers(instantiated);
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try std.testing.expectEqual(pool.idx_string, members[0]);
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(members[1]).?);
}

test "isAssignableTo target intersection requires every member" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // target: { a: number } & { b: string }
    const a_name = pool.addName(allocator, "a");
    const left = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_number, .optional = false },
    });
    const b_name = pool.addName(allocator, "b");
    const right = pool.addRecord(allocator, &.{
        .{ .name_start = b_name.start, .name_len = b_name.len, .type_idx = pool.idx_string, .optional = false },
    });
    const target = pool.addIntersection(allocator, &.{ left, right });

    // source has both fields - assignable
    const both = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_number, .optional = false },
        .{ .name_start = b_name.start, .name_len = b_name.len, .type_idx = pool.idx_string, .optional = false },
    });
    try std.testing.expect(pool.isAssignableTo(both, target));

    // source has only one - not assignable
    try std.testing.expect(!pool.isAssignableTo(left, target));
}

test "isAssignableTo source intersection any member assignable" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // source: string & number; target: string. At least one member assignable.
    const source = pool.addIntersection(allocator, &.{ pool.idx_string, pool.idx_number });
    try std.testing.expect(pool.isAssignableTo(source, pool.idx_string));
    try std.testing.expect(pool.isAssignableTo(source, pool.idx_number));
    // Target not in source - not assignable.
    try std.testing.expect(!pool.isAssignableTo(source, pool.idx_boolean));
}

test "isAssignableTo source intersection combines record fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const a_name = pool.addName(allocator, "a");
    const left = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_number, .optional = false },
    });
    const b_name = pool.addName(allocator, "b");
    const right = pool.addRecord(allocator, &.{
        .{ .name_start = b_name.start, .name_len = b_name.len, .type_idx = pool.idx_string, .optional = false },
    });
    const source = pool.addIntersection(allocator, &.{ left, right });
    const target = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_number, .optional = false },
        .{ .name_start = b_name.start, .name_len = b_name.len, .type_idx = pool.idx_string, .optional = false },
    });

    try std.testing.expect(pool.isAssignableTo(source, target));

    const wrong_target = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_string, .optional = false },
        .{ .name_start = b_name.start, .name_len = b_name.len, .type_idx = pool.idx_string, .optional = false },
    });
    try std.testing.expect(!pool.isAssignableTo(source, wrong_target));
}

test "isAssignableTo refuses unresolved names on either side" {
    // D1 amendment A1, applied. Before it, each of these answered true because
    // the pool could not look, and a caller could not tell that apart from a
    // checked yes.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const t_array_of_param = pool.addArray(allocator, t_param);
    const strings = pool.addArray(allocator, pool.idx_string);

    // string[] -> T[]
    try std.testing.expect(!pool.isAssignableTo(strings, t_array_of_param));
    // tuple of string literals -> T[]
    const lit = parseTypeText(&pool, allocator, "\"alice\"");
    const tuple = pool.addTuple(allocator, &.{ lit, lit });
    try std.testing.expect(!pool.isAssignableTo(tuple, t_array_of_param));
    // T -> string (return-position: `const head: string = first<string>(xs)`)
    try std.testing.expect(!pool.isAssignableTo(t_param, pool.idx_string));
    // Unresolved named ref -> number
    const ref = parseTypeText(&pool, allocator, "SomeAlias");
    try std.testing.expect(!pool.isAssignableTo(ref, pool.idx_number));
    // Concrete mismatches still reject
    try std.testing.expect(!pool.isAssignableTo(pool.idx_number, pool.idx_string));

    // The reporting half tells an unresolved name apart from a real mismatch,
    // which is the whole reason refusing is usable rather than mystifying.
    try std.testing.expectEqualStrings("T", pool.firstUnresolvedName(t_array_of_param).?);
    try std.testing.expectEqualStrings("SomeAlias", pool.firstUnresolvedName(ref).?);
    try std.testing.expect(pool.firstUnresolvedName(strings) == null);

    // Substituting first is what makes a generic call site check for real,
    // which is the job inference does for the author. A refusal above is never
    // what a well-formed call site sees: `checkCallArgs` substitutes before it
    // compares, and reports the call rather than its arguments when it cannot.
    const substituted = pool.instantiate(allocator, t_array_of_param, &.{"T"}, &.{pool.idx_string}, 0);
    try std.testing.expect(pool.firstUnresolvedName(substituted) == null);
    try std.testing.expect(pool.isAssignableTo(strings, substituted));
}

test "a name nested in a compound type resolves during the comparison" {
    // The pool holds no alias table, so before `RefResolver` a name resolved
    // only where the caller had already resolved it - the top level. `Todo`
    // as a return type worked and the `Todo` inside `Todo[]` did not, and the
    // A1 fail-open above hid the difference by answering true for both.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const todo = parseTypeText(&pool, allocator, "{ text: string, done: boolean }");
    const todo_ref = pool.addRef(allocator, "Todo");
    const todos = pool.addArray(allocator, todo_ref);
    const literal_todos = pool.addArray(allocator, todo);

    const Table = struct {
        ref: TypeIndex,
        target: TypeIndex,
        fn resolve(ctx: *const anyopaque, idx: TypeIndex) TypeIndex {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return if (idx == self.ref) self.target else idx;
        }
    };
    const table = Table{ .ref = todo_ref, .target = todo };
    const resolver = TypePool.RefResolver{ .ctx = &table, .resolve = Table.resolve };

    try std.testing.expect(!pool.isAssignableTo(literal_todos, todos));
    try std.testing.expect(pool.isAssignableToWith(literal_todos, todos, resolver));

    // A name the resolver does not know stays unresolved, so A1 still refuses.
    const unknown_ref = pool.addRef(allocator, "Absent");
    try std.testing.expect(!pool.isAssignableToWith(todo, unknown_ref, resolver));
}

test "readonly array variance holds in both directions" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const mutable = pool.addArray(allocator, pool.idx_string);
    const readonly = pool.addReadonlyArray(allocator, pool.idx_string);

    try std.testing.expect(pool.isAssignableTo(mutable, readonly));
    try std.testing.expect(!pool.isAssignableTo(readonly, mutable));
    try std.testing.expect(pool.isAssignableTo(readonly, readonly));

    // A mismatched element type still rejects in the permitted direction.
    const readonly_numbers = pool.addReadonlyArray(allocator, pool.idx_number);
    try std.testing.expect(!pool.isAssignableTo(mutable, readonly_numbers));
}

test "readonly array canonical spelling parses and prints" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const modifier = parseTypeText(&pool, allocator, "readonly string[]");
    try std.testing.expect(pool.isReadonlyArray(modifier));
    try std.testing.expectEqual(pool.idx_string, pool.getArrayElement(modifier));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("readonly string[]", pool.formatType(modifier, &buf));

    // The bare spelling is still a mutable array.
    const plain = parseTypeText(&pool, allocator, "string[]");
    try std.testing.expect(!pool.isReadonlyArray(plain));
}

test "Bytes resolves from its identifier and prints as Bytes" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const parsed = parseTypeText(&pool, allocator, "Bytes");
    try std.testing.expectEqual(pool.idx_bytes, parsed);
    try std.testing.expectEqual(TypeTag.t_bytes, pool.getTag(parsed).?);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Bytes", pool.formatType(parsed, &buf));

    // It is a name, so the array suffix applies to it like any other.
    const list = parseTypeText(&pool, allocator, "Bytes[]");
    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(list).?);
    try std.testing.expectEqual(pool.idx_bytes, pool.getArrayElement(list));

    // And it is not an unresolved name, which is what the frozen-signature
    // gate refuses and what a bare `t_ref` would have made it.
    try std.testing.expect(pool.firstUnresolvedName(parsed) == null);
}

test "a string is not a Bytes and a Bytes is not a string" {
    // Spec 6.3 exists to stop a text string standing in for an octet buffer.
    // Assignability in either direction would put it back.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try std.testing.expect(!pool.isAssignableTo(pool.idx_string, pool.idx_bytes));
    try std.testing.expect(!pool.isAssignableTo(pool.idx_bytes, pool.idx_string));

    // Nor is it a number, nor an array of them - the shape an octet list has
    // before `bytesFromOctets` reads it.
    const octets = parseTypeText(&pool, allocator, "number[]");
    try std.testing.expect(!pool.isAssignableTo(octets, pool.idx_bytes));
    try std.testing.expect(!pool.isAssignableTo(pool.idx_bytes, octets));

    // Assignable to itself and to `unknown`, and that is the whole list.
    try std.testing.expect(pool.isAssignableTo(pool.idx_bytes, pool.idx_bytes));
    try std.testing.expect(pool.isAssignableTo(pool.idx_bytes, pool.idx_unknown));
    try std.testing.expect(!pool.isAssignableTo(pool.idx_unknown, pool.idx_bytes));

    // `Bytes` is a singleton index, so every comparison of two plain Bytes is
    // settled by index identity before the tag ever matters. The tag rule is
    // reached through a brand, which mints a second node carrying `t_bytes` -
    // measured by deleting `.t_bytes` from that rule, which leaves every
    // assertion above passing and fails only the two below.
    const blob = pool.addNominalAlias(allocator, pool.idx_bytes, "Blob");
    const blob_again = pool.addNominalAlias(allocator, pool.idx_bytes, "Blob");
    try std.testing.expect(pool.isAssignableTo(blob, pool.idx_bytes));
    try std.testing.expect(pool.isAssignableTo(blob_again, blob));
    // And the brand is still one-way.
    try std.testing.expect(!pool.isAssignableTo(pool.idx_bytes, blob));
}

test "object is object-like at every depth, not only at the top" {
    // `TypeEnv` held this rule and applied it only at the top of a
    // comparison, so a record reaching an `object`-typed field was refused
    // while the same record reaching an `object`-typed parameter was
    // admitted. Found by giving `FetchOptions` an `object`-typed `headers`
    // field, which then refused every handler that sets one.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const object_ref = pool.addRef(allocator, "object");
    const inner = pool.addRecord(allocator, &.{
        .{
            .name_start = pool.addName(allocator, "Accept").start,
            .name_len = 6,
            .type_idx = pool.idx_string,
            .optional = false,
        },
    });

    // Top level, which held before.
    try std.testing.expect(pool.isAssignableTo(inner, object_ref));

    // Nested in a readonly field, `object` accepts a record covariantly, while
    // a mutable field stays invariant so a wider alias cannot overwrite it.
    const h = pool.addName(allocator, "headers");
    const readonly_target = pool.addRecord(allocator, &.{
        .{ .name_start = h.start, .name_len = h.len, .type_idx = object_ref, .optional = true, .readonly = true },
    });
    const mutable_target = pool.addRecord(allocator, &.{
        .{ .name_start = h.start, .name_len = h.len, .type_idx = object_ref, .optional = true },
    });
    const source = pool.addRecord(allocator, &.{
        .{ .name_start = h.start, .name_len = h.len, .type_idx = inner, .optional = false },
    });
    try std.testing.expect(pool.isAssignableTo(source, readonly_target));
    try std.testing.expect(!pool.isAssignableTo(source, mutable_target));

    // And it still means something: a scalar is not object-like, at either
    // depth. Without this half the rule would read as "admit everything".
    try std.testing.expect(!pool.isAssignableTo(pool.idx_number, object_ref));
    const scalar_source = pool.addRecord(allocator, &.{
        .{ .name_start = h.start, .name_len = h.len, .type_idx = pool.idx_number, .optional = false },
    });
    try std.testing.expect(!pool.isAssignableTo(scalar_source, readonly_target));
    try std.testing.expect(!pool.isAssignableTo(scalar_source, mutable_target));
}

test "Bytes is not assignable to object" {
    // The request side of the HTTP ABI depends on this: `object` is the name
    // the coarse binding kind resolves to, and a Bytes reaching a parameter
    // declared `object` would be the property reads spec 6.3 refuses.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const object_ref = pool.addRef(allocator, "object");
    try std.testing.expect(!pool.isAssignableTo(pool.idx_bytes, object_ref));
    try std.testing.expect(!pool.isAssignableTo(object_ref, pool.idx_bytes));

    // The positive control: without it the assertion above would hold for any
    // pair at all, which is a weaker fact than the one claimed.
    try std.testing.expect(pool.isAssignableTo(pool.idx_bytes, pool.idx_bytes));
}

test "two independently parsed Bytes share a canonical digest" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const a = parseTypeText(&pool, allocator, "Bytes");
    const b = parseTypeText(&pool, allocator, " Bytes ");

    try std.testing.expectEqualStrings(
        try type_key.typeKey(&pool, allocator, a),
        try type_key.typeKey(&pool, allocator, b),
    );

    // And it is its own identity, not a string's.
    try std.testing.expect(!std.mem.eql(
        u8,
        try type_key.typeKey(&pool, allocator, a),
        try type_key.typeKey(&pool, allocator, pool.idx_string),
    ));
}

test "a readonly field cannot be dropped in record assignability" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const n = pool.addName(allocator, "id");
    const writable = pool.addRecord(allocator, &.{
        .{ .name_start = n.start, .name_len = n.len, .type_idx = pool.idx_string, .optional = false },
    });
    const frozen = pool.addRecord(allocator, &.{
        .{ .name_start = n.start, .name_len = n.len, .type_idx = pool.idx_string, .optional = false, .readonly = true },
    });

    try std.testing.expect(pool.isAssignableTo(writable, frozen));
    try std.testing.expect(!pool.isAssignableTo(frozen, writable));
}

test "the nominal direction is asymmetric and keyed by name" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const user_id = pool.addNominalAlias(allocator, pool.idx_string, "UserId");
    const order_id = pool.addNominalAlias(allocator, pool.idx_string, "OrderId");
    // The same `distinct type` resolved twice: two indices, one type.
    const user_id_again = pool.addNominalAlias(allocator, pool.idx_string, "UserId");

    // A distinct value supports the operations of its base type.
    try std.testing.expect(pool.isAssignableTo(user_id, pool.idx_string));
    // Nothing gets in without the brand.
    try std.testing.expect(!pool.isAssignableTo(pool.idx_string, user_id));
    try std.testing.expect(!pool.isAssignableTo(order_id, user_id));
    // But the same brand is the same type, whichever node carries it.
    try std.testing.expect(pool.isAssignableTo(user_id_again, user_id));
    try std.testing.expect(pool.isAssignableTo(user_id, user_id_again));
}

test "a legacy empty origin cannot match a resolved nominal origin" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);
    const legacy = pool.addNominalAlias(allocator, pool.idx_string, "Id");
    const modern = pool.addNominalAliasWithOrigin(
        allocator,
        pool.idx_string,
        "Id",
        .{ .module_path = "/app/id.ts", .declaration_start = 12 },
        .explicit_only,
    );
    try std.testing.expect(!pool.isAssignableTo(legacy, modern));
}

test "a recursive type terminates instead of recursing to the stack end" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    // Build `{ next: <self> }` twice, then ask whether one is assignable to
    // the other. Without D1 amendment A2's assumption set the walk never ends.
    const a_name = pool.addName(allocator, "next");
    const a = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_undefined, .optional = false },
    });
    const b = pool.addRecord(allocator, &.{
        .{ .name_start = a_name.start, .name_len = a_name.len, .type_idx = pool.idx_undefined, .optional = false },
    });
    for (pool.fields.items) |*field| {
        if (field.type_idx == pool.idx_undefined) field.type_idx = if (field.name_start == a_name.start) a else b;
    }
    pool.fields.items[0].type_idx = a;
    pool.fields.items[1].type_idx = b;

    try std.testing.expect(pool.isAssignableTo(a, b));
    try std.testing.expect(pool.isAssignableTo(b, a));
}

test "addRecord fails closed when field start cannot fit" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    try pool.fields.resize(allocator, @as(usize, std.math.maxInt(u16)) + 1);

    const idx = pool.addRecord(allocator, &.{.{
        .name_start = 0,
        .name_len = 0,
        .type_idx = pool.idx_string,
        .optional = false,
    }});
    try std.testing.expectEqual(null_type_idx, idx);
    try std.testing.expectError(error.TypePoolCapacityExceeded, pool.ensureHealthy());
}

test "addFunctionWithReturn fails closed when params cannot be packed" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var params: [16]FuncParam = undefined;
    for (&params, 0..) |*param, i| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "p{d}", .{i});
        const n = pool.addName(allocator, name);
        param.* = .{
            .name_start = n.start,
            .name_len = n.len,
            .type_idx = pool.idx_string,
            .optional = false,
        };
    }

    const idx = pool.addFunctionWithReturn(allocator, params[0..], pool.idx_void);
    try std.testing.expectEqual(null_type_idx, idx);
    try std.testing.expectError(error.TypePoolCapacityExceeded, pool.ensureHealthy());
}

test "instantiate preserves records wider than old stack buffers" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    var fields: [33]RecordField = undefined;
    for (&fields, 0..) |*field, i| {
        var name_buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "f{d}", .{i});
        const n = pool.addName(allocator, name);
        field.* = .{
            .name_start = n.start,
            .name_len = n.len,
            .type_idx = t_param,
            .optional = false,
        };
    }

    const record = pool.addRecord(allocator, fields[0..]);
    const instantiated = pool.instantiate(allocator, record, &.{"T"}, &.{pool.idx_string}, 0);
    const out = pool.getRecordFields(instantiated);
    try std.testing.expectEqual(@as(usize, fields.len), out.len);
    for (out) |field| {
        try std.testing.expectEqual(pool.idx_string, field.type_idx);
    }
}

test "instantiate preserves generic app args wider than old stack buffers" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const base = pool.addRef(allocator, "Box");
    var args: [17]TypeIndex = @as([17]TypeIndex, @splat(t_param));

    const app = pool.addGenericApp(allocator, base, args[0..]);
    const instantiated = pool.instantiate(allocator, app, &.{"T"}, &.{pool.idx_string}, 0);
    const info = pool.getGenericAppInfo(instantiated);
    try std.testing.expectEqual(@as(usize, args.len), info.args.len);
    for (info.args) |arg| {
        try std.testing.expectEqual(pool.idx_string, arg);
    }
}

test "parseTypeText keeps unions wider than thirty two members" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var source_buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&source_buf);
    for (0..40) |i| {
        if (i > 0) try writer.writeAll(" | ");
        try writer.print("\"k{d}\"", .{i});
    }

    const idx = parseTypeText(&pool, allocator, writer.buffer[0..writer.end]);
    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 40), pool.getUnionMembers(idx).len);
}

test "parseTypeText keeps record fields wider than thirty two fields" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var source_buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&source_buf);
    try writer.writeByte('{');
    for (0..40) |i| {
        try writer.print(" f{d}: string;", .{i});
    }
    try writer.writeAll(" }");

    const idx = parseTypeText(&pool, allocator, writer.buffer[0..writer.end]);
    try std.testing.expectEqual(TypeTag.t_record, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 40), pool.getRecordFields(idx).len);
}

test "parseTypeText keeps generic app args wider than eight args" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var source_buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&source_buf);
    try writer.writeAll("Box<");
    for (0..12) |i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll("string");
    }
    try writer.writeByte('>');

    const idx = parseTypeText(&pool, allocator, writer.buffer[0..writer.end]);
    try std.testing.expectEqual(TypeTag.t_generic_app, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 12), pool.getGenericAppInfo(idx).args.len);
}

test "parseTypeText keeps template literal parts wider than sixteen parts" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    var source_buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&source_buf);
    try writer.writeByte('`');
    for (0..18) |i| {
        try writer.print("p{d}${{string}}", .{i});
    }
    try writer.writeByte('`');

    const idx = parseTypeText(&pool, allocator, writer.buffer[0..writer.end]);
    try std.testing.expectEqual(TypeTag.t_template_literal, pool.getTag(idx).?);
    try std.testing.expectEqual(@as(usize, 36), pool.getTemplateParts(idx).len);
}

test "a template literal type is assignable to string" {
    // Every value of `` `/api/${string}` `` is a string, so the pattern type is
    // a subtype of `string`. Without this the type could be constructed and not
    // used: returning one from a function declared `: string`, or binding one
    // to a `string`, was refused as "type '`/api/${string}`' is not assignable
    // to type 'string'". The reverse direction stays refused - a bare string
    // does not match the pattern.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const route = parseTypeText(&pool, allocator, "`/api/${string}`");
    try std.testing.expectEqual(TypeTag.t_template_literal, pool.getTag(route).?);

    try std.testing.expect(pool.isAssignableTo(route, pool.idx_string));
    try std.testing.expect(!pool.isAssignableTo(pool.idx_string, route));

    // The rule is about `string` and nothing wider: a pattern type is not a
    // number, and it does not become assignable to some other pattern.
    try std.testing.expect(!pool.isAssignableTo(route, pool.idx_number));
    const other = parseTypeText(&pool, allocator, "`/v2/${string}`");
    try std.testing.expect(!pool.isAssignableTo(route, other));
}

test "instantiate substitutes through a function type" {
    // `type F<T> = (x: T) => T`. Without the `t_function` case the body came
    // back with `T` still in both positions, so a call through the alias
    // checked against a type variable and accepted anything.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const x_name = pool.addName(allocator, "x");
    const body = pool.addFunctionWithReturn(allocator, &.{
        .{ .name_start = x_name.start, .name_len = x_name.len, .type_idx = t_param, .optional = false },
    }, t_param);

    const instantiated = pool.instantiate(allocator, body, &.{"T"}, &.{pool.idx_string}, 0);
    try std.testing.expectEqual(TypeTag.t_function, pool.getTag(instantiated).?);
    const info = pool.getFunctionInfo(instantiated);
    try std.testing.expectEqual(@as(usize, 1), info.params.len);
    try std.testing.expectEqual(pool.idx_string, info.params[0].type_idx);
    try std.testing.expectEqual(pool.idx_string, info.ret);
}

test "instantiate substitutes every element of a tuple" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const tuple = pool.addTuple(allocator, &.{ t_param, pool.idx_number, t_param });

    const instantiated = pool.instantiate(allocator, tuple, &.{"T"}, &.{pool.idx_boolean}, 0);
    try std.testing.expectEqual(TypeTag.t_tuple, pool.getTag(instantiated).?);
    const elements = pool.getTupleElements(instantiated);
    try std.testing.expectEqual(@as(usize, 3), elements.len);
    try std.testing.expectEqual(pool.idx_boolean, elements[0]);
    try std.testing.expectEqual(pool.idx_number, elements[1]);
    try std.testing.expectEqual(pool.idx_boolean, elements[2]);
}

test "a union keeps the wider of two records" {
    // Step 5 dropped any member assignable to another, and between records
    // assignability is width subtyping - so the member carrying the extra
    // field is the assignable one, and dropping it deleted the variant the
    // author declared. `zts check --json` then published one object schema
    // where the source has two.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const narrow = parseTypeText(&pool, allocator, "{ id: string }");
    const wide = parseTypeText(&pool, allocator, "{ id: string; error: string }");
    const joined = pool.addUnion(allocator, &.{ narrow, wide });

    try std.testing.expectEqual(TypeTag.t_union, pool.getTag(joined).?);
    try std.testing.expectEqual(@as(usize, 2), pool.getUnionMembers(joined).len);

    // The control: a literal beside its own base still collapses, which is what
    // subsumption is for.
    const collapsed = pool.addUnion(allocator, &.{ pool.idx_string, parseTypeText(&pool, allocator, "\"a\"") });
    try std.testing.expectEqual(pool.idx_string, collapsed);
}

test "instantiate keeps the readonly flag on an array" {
    // `addArray` writes `data.b = 0`, which is the flag, so instantiation must
    // preserve the readonly bit carried by the canonical `readonly T[]` form.
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const frozen = pool.addReadonlyArray(allocator, t_param);
    const instantiated = pool.instantiate(allocator, frozen, &.{"T"}, &.{pool.idx_string}, 0);

    try std.testing.expectEqual(TypeTag.t_array, pool.getTag(instantiated).?);
    try std.testing.expectEqual(pool.idx_string, pool.getArrayElement(instantiated));
    try std.testing.expect(pool.isReadonlyArray(instantiated));
    try std.testing.expect(!pool.isAssignableTo(instantiated, pool.addArray(allocator, pool.idx_string)));

    // The control: a mutable array instantiates to a mutable array.
    const plain = pool.addArray(allocator, t_param);
    const plain_out = pool.instantiate(allocator, plain, &.{"T"}, &.{pool.idx_string}, 0);
    try std.testing.expect(!pool.isReadonlyArray(plain_out));
}

test "a literal string past 255 bytes fails closed instead of sharing a node" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);
    var long_a: [300]u8 = @splat('a');
    var long_b: [300]u8 = @splat('a');
    long_b[299] = 'b';
    try std.testing.expectEqual(null_type_idx, pool.addLiteralString(allocator, &long_a));
    try std.testing.expectEqual(null_type_idx, pool.addLiteralString(allocator, &long_b));
    try std.testing.expectError(error.TypePoolCapacityExceeded, pool.ensureHealthy());
}

test "a readonly tuple keeps its elements and stays readonly through instantiate" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const t_param = pool.addGenericParam(allocator, "T");
    const mutable = pool.addTuple(allocator, &.{ t_param, pool.idx_number });
    const readonly = pool.addReadonlyTuple(allocator, mutable);

    try std.testing.expect(!pool.isReadonlyTuple(mutable));
    try std.testing.expect(pool.isReadonlyTuple(readonly));
    try std.testing.expectEqual(@as(usize, 2), pool.getTupleElements(readonly).len);
    try std.testing.expect(!pool.isReadonlyTuple(pool.idx_number));

    const instantiated = pool.instantiate(allocator, readonly, &.{"T"}, &.{pool.idx_string}, 0);
    try std.testing.expect(pool.isReadonlyTuple(instantiated));
    try std.testing.expectEqual(pool.idx_string, pool.getTupleElements(instantiated)[0]);
}

test "instantiate substitutes type parameters inside Dict and template literal types" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const k_param = pool.addGenericParam(allocator, "K");
    const v_param = pool.addGenericParam(allocator, "V");
    const dict = pool.addDict(allocator, k_param, v_param);
    const inst_dict = pool.instantiate(allocator, dict, &.{ "K", "V" }, &.{ pool.idx_string, pool.idx_number }, 0);
    try std.testing.expectEqual(TypeTag.t_dict, pool.getTag(inst_dict).?);
    try std.testing.expectEqual(pool.idx_string, pool.getDictKey(inst_dict));
    try std.testing.expectEqual(pool.idx_number, pool.getDictValue(inst_dict));

    const prefix = pool.addName(allocator, "prefix:");
    const tmpl = pool.addTemplateLiteral(allocator, &.{
        .{ .kind = .literal, .name_start = prefix.start, .name_len = prefix.len },
        .{ .kind = .type_slot, .type_idx = k_param },
    });
    const inst_tmpl = pool.instantiate(allocator, tmpl, &.{"K"}, &.{pool.idx_string}, 0);
    try std.testing.expectEqual(TypeTag.t_template_literal, pool.getTag(inst_tmpl).?);
    const parts = pool.getTemplateParts(inst_tmpl);
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqual(.literal, parts[0].kind);
    try std.testing.expectEqual(.type_slot, parts[1].kind);
    try std.testing.expectEqual(pool.idx_string, parts[1].type_idx);
}

test "readonly record fields cannot be dropped in assignment" {
    const allocator = std.testing.allocator;
    var pool = TypePool.init(allocator);
    defer pool.deinit(allocator);

    const ro_rec = parseTypeText(&pool, allocator, "{ readonly x: number }");
    const rw_rec = parseTypeText(&pool, allocator, "{ x: number }");
    try std.testing.expect(!pool.isAssignableTo(ro_rec, rw_rec));
    try std.testing.expect(pool.isAssignableTo(rw_rec, ro_rec));
}
