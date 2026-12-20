//! The rule for the literal that a call argument stands for. The strict
//! checker (ZTS602), the contract builder (env names and egress URLs), and
//! the flow interpreter (the `env.public` label) share it, so one argument
//! gets one answer in all three. A `lit_string` or `lit_int` stands for
//! itself. An identifier stands for the literal of the `const` that it names,
//! through a chain of `const` identifiers. The declaration matches by binding
//! identity (`scope_id` and `slot`), never by name, and an upvalue is never
//! static.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const packBindingKey = @import("binding_key.zig").packBindingKey;

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;

/// The most identifier links the rule follows, as in `route_resolution`.
const max_depth = 8;

/// The initializer of each `const` declaration of one module, by binding
/// identity.
pub const Index = struct {
    initializers: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,

    pub fn build(allocator: std.mem.Allocator, view: IrView) std.mem.Allocator.Error!Index {
        var index: Index = .{};
        errdefer index.deinit(allocator);
        for (0..view.nodeCount()) |position| {
            const declaration: NodeIndex = @intCast(position);
            if (view.getTag(declaration) != .var_decl) continue;
            const decl = view.getVarDecl(declaration) orelse continue;
            if (decl.kind != .@"const") continue;
            try index.initializers.put(allocator, packBindingKey(decl.binding.scope_id, decl.binding.slot), decl.init);
        }
        return index;
    }

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        self.initializers.deinit(allocator);
    }

    /// The `lit_string` or `lit_int` node that `argument` stands for, or null.
    pub fn node(self: *const Index, view: IrView, argument: NodeIndex) ?NodeIndex {
        var current = argument;
        for (0..max_depth + 1) |_| {
            switch (view.getTag(current) orelse return null) {
                .lit_string, .lit_int => return current,
                .identifier => {
                    const binding = view.getBinding(current) orelse return null;
                    if (binding.kind != .local and binding.kind != .global) return null;
                    current = self.initializers.get(packBindingKey(binding.scope_id, binding.slot)) orelse return null;
                },
                else => return null,
            }
        }
        return null;
    }

    /// The text of the string literal that `argument` stands for.
    pub fn string(self: *const Index, view: IrView, argument: NodeIndex) ?[]const u8 {
        const literal = self.node(view, argument) orelse return null;
        if (view.getTag(literal) != .lit_string) return null;
        return view.getString(view.getStringIdx(literal) orelse return null);
    }
};
