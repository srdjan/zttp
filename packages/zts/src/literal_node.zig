//! The rule for the literal that a call argument stands for, and for the
//! status of a `Response`. The strict checker (ZTS602), the contract builder
//! (env names, egress URLs, response status), the flow interpreter (the
//! `env.public` label), the path generator, the type checker, and the handler
//! analyzer share it, so one argument gets one answer at every site. A
//! `lit_string` or `lit_int` stands for itself. An identifier stands for the
//! literal of the `const` that it names, through a chain of `const`
//! identifiers. The declaration matches by binding identity (`scope_id` and
//! `slot`), never by name, and an upvalue is never static.
//!
//! The status rule: an integer literal from 100 to 599 is a known status. A
//! literal outside that range, a negated integer, and a float literal are
//! refused (ZTS203), because the runtime sends 500 or 200 for them and a
//! contract that records the written number would be wrong. Any other value
//! is unknown.

const std = @import("std");
const ir = @import("parser/ir.zig");
const object = @import("object.zig");

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;

/// The most identifier links the rule follows, as in `route_resolution`.
const max_depth = 8;

/// The lowest and the highest status that a response can carry.
const min_status = 100;
const max_status = 599;

/// What a status value is.
pub const StatusValue = union(enum) {
    /// An integer literal from 100 to 599.
    known: u16,
    /// A literal that the runtime does not send as written: an integer outside
    /// 100 to 599, a negated integer, or a float.
    refused,
    /// Any other value.
    unknown,
};

/// The status of a `Response` helper call.
pub const Status = union(enum) {
    known: u16,
    unknown,
};

/// A binding, by scope and slot.
const BindingKey = struct {
    scope_id: ir.ScopeId,
    slot: u16,
};

/// The initializer of each `const` declaration of one module, by binding
/// identity.
pub const Index = struct {
    initializers: std.AutoHashMapUnmanaged(BindingKey, NodeIndex) = .empty,

    pub fn build(allocator: std.mem.Allocator, view: IrView) std.mem.Allocator.Error!Index {
        var index: Index = .{};
        errdefer index.deinit(allocator);
        for (0..view.nodeCount()) |position| {
            const declaration: NodeIndex = @intCast(position);
            if (view.getTag(declaration) != .var_decl) continue;
            const decl = view.getVarDecl(declaration) orelse continue;
            if (decl.kind != .@"const") continue;
            try index.initializers.put(allocator, .{ .scope_id = decl.binding.scope_id, .slot = decl.binding.slot }, decl.init);
        }
        return index;
    }

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        self.initializers.deinit(allocator);
    }

    /// The final initializer behind `argument`: the node itself when it is not
    /// an identifier, else the node at the end of the `const` chain. Null when
    /// a link is not a local or global `const`, or the chain is too long.
    pub fn resolve(self: *const Index, view: IrView, argument: NodeIndex) ?NodeIndex {
        var current = argument;
        for (0..max_depth + 1) |_| {
            const tag = view.getTag(current) orelse return null;
            if (tag != .identifier) return current;
            const binding = view.getBinding(current) orelse return null;
            if (binding.kind != .local and binding.kind != .global) return null;
            current = self.initializers.get(.{ .scope_id = binding.scope_id, .slot = binding.slot }) orelse return null;
        }
        return null;
    }

    /// The `lit_string` or `lit_int` node that `argument` stands for, or null.
    pub fn node(self: *const Index, view: IrView, argument: NodeIndex) ?NodeIndex {
        const literal = self.resolve(view, argument) orelse return null;
        return switch (view.getTag(literal) orelse return null) {
            .lit_string, .lit_int => literal,
            else => null,
        };
    }

    /// The text of the string literal that `argument` stands for.
    pub fn string(self: *const Index, view: IrView, argument: NodeIndex) ?[]const u8 {
        const literal = self.node(view, argument) orelse return null;
        if (view.getTag(literal) != .lit_string) return null;
        return view.getString(view.getStringIdx(literal) orelse return null);
    }

    /// What `value` is as a response status.
    pub fn statusValue(self: *const Index, view: IrView, value: NodeIndex) StatusValue {
        const literal = self.resolve(view, value) orelse return .unknown;
        switch (view.getTag(literal) orelse return .unknown) {
            .lit_int => {
                const number = view.getIntValue(literal) orelse return .unknown;
                if (number < min_status or number > max_status) return .refused;
                return .{ .known = @intCast(number) };
            },
            .lit_float => return .refused,
            .unary_op => {
                const unary = view.getUnary(literal) orelse return .unknown;
                if (unary.op != .neg) return .unknown;
                const operand = self.resolve(view, unary.operand) orelse return .unknown;
                return switch (view.getTag(operand) orelse return .unknown) {
                    .lit_int, .lit_float => .refused,
                    else => .unknown,
                };
            },
            else => return .unknown,
        }
    }

    /// The status of the init argument of `Response.json`, `text`, `html`, or
    /// `rawJson`. A missing init, or an object literal with no `status` and no
    /// spread, is 200. A spread makes the status unknown until a later
    /// `status` member. A `status` member gives its status value, and a
    /// refused value is unknown here: the type checker refuses it. Any other
    /// init is unknown.
    pub fn optionsStatus(self: *const Index, view: IrView, options: ?NodeIndex) Status {
        const init = options orelse return .{ .known = 200 };
        if (view.getTag(init) != .object_literal) return .unknown;
        const literal = view.getObject(init) orelse return .unknown;
        var result: Status = .{ .known = 200 };
        for (0..literal.properties_count) |position| {
            const member = view.getListIndex(literal.properties_start, @intCast(position));
            if (view.getTag(member) != .object_property) {
                result = .unknown;
                continue;
            }
            const property = view.getProperty(member) orelse return .unknown;
            const is_status = isStatusKey(view, property.key) orelse return .unknown;
            if (!is_status) continue;
            result = switch (self.statusValue(view, property.value)) {
                .known => |status| .{ .known = status },
                .refused, .unknown => .unknown,
            };
        }
        return result;
    }

    /// The status of `Response.redirect`: its status argument, or 302.
    pub fn redirectStatus(self: *const Index, view: IrView, status_argument: ?NodeIndex) Status {
        const argument = status_argument orelse return .{ .known = 302 };
        return switch (self.statusValue(view, argument)) {
            .known => |status| .{ .known = status },
            .refused, .unknown => .unknown,
        };
    }
};

/// Whether an object key spells `status`, or null when the key cannot be
/// read: it might be `status`, so the caller treats the status as unknown.
fn isStatusKey(view: IrView, key: NodeIndex) ?bool {
    switch (view.getTag(key) orelse return null) {
        .identifier => {
            const binding = view.getBinding(key) orelse return null;
            return binding.name_atom == @backingInt(object.Atom.status);
        },
        .lit_string => {
            const text = view.getString(view.getStringIdx(key) orelse return null) orelse return null;
            return std.mem.eql(u8, text, "status");
        },
        else => return null,
    }
}
