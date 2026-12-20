//! The rules for reading a Result use that the verifier walk
//! (`handler_verifier.zig`, ZTS303) and the proof lowerer (`proof_ir.zig`,
//! `results_proved`) share. Each caller keeps its own walk and its own
//! coverage decision. Only the classification of a member, a reference, a
//! guard condition, and a declaration lives here.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const object = @import("zts-engine").object;
const context = @import("zts-engine").context;
const module_facts_mod = @import("module_facts.zig");

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;
const null_node = ir.null_node;

/// The field of a Result that a member read names.
pub const MemberKind = enum { ok, value, unwrap, @"error", errors, other };

/// The field that `member` names. A computed key counts only as a string
/// literal. Any other computed key is `other`.
pub fn memberKind(view: IrView, member: ir.Node.MemberExpr) MemberKind {
    if (member.computed != null_node) {
        if (view.getTag(member.computed) != .lit_string) return .other;
        const string_index = view.getStringIdx(member.computed) orelse return .other;
        const name = view.getString(string_index) orelse return .other;
        return std.meta.stringToEnum(MemberKind, name) orelse .other;
    }
    if (member.property == @backingInt(object.Atom.ok)) return .ok;
    if (member.property == @backingInt(object.Atom.value)) return .value;
    if (member.property == @backingInt(object.Atom.unwrap)) return .unwrap;
    if (member.property == @backingInt(object.Atom.@"error")) return .@"error";
    if (member.property == @backingInt(object.Atom.errors)) return .errors;
    return .other;
}

/// How one identifier relates to the Result bindings of the program.
pub const Reference = union(enum) {
    /// Not a Result binding.
    none,
    /// The index of the binding in the binding list.
    ordinal: u32,
    /// An upvalue whose name matches several Result bindings, or a key that
    /// two Result bindings share. The IR cannot say which one it is.
    ambiguous,
};

/// Which Result binding an identifier names. An upvalue names its binding by
/// atom, so it resolves only when exactly one Result binding has that name. A
/// binding that is not a Result and shares the name adds no refusal. Each item
/// of `bindings` has `scope_id`, `slot`, and `name_atom`.
pub fn reference(view: IrView, bindings: anytype, identifier: NodeIndex) Reference {
    if (view.getTag(identifier) != .identifier) return .none;
    const binding = view.getBinding(identifier) orelse return .none;
    var found: ?u32 = null;
    for (bindings, 0..) |declared, ordinal| {
        const same = if (binding.kind == .upvalue)
            declared.name_atom == binding.name_atom
        else
            declared.scope_id == binding.scope_id and declared.slot == binding.slot;
        if (!same) continue;
        if (found != null) return .ambiguous;
        found = @intCast(ordinal);
    }
    if (found) |ordinal| return .{ .ordinal = ordinal };
    return .none;
}

/// The guard that an `if` condition forms.
pub const Guard = struct {
    ordinal: u32,
    /// The condition is `!b.ok`.
    negated: bool,
};

/// The guard that a condition forms: exactly `b.ok` or `!b.ok` on a Result
/// binding. Every other condition is not a guard.
pub fn guard(view: IrView, bindings: anytype, condition: NodeIndex) ?Guard {
    var negated = false;
    var subject = view.unwrapTransparent(condition);
    if (view.getTag(subject) == .unary_op) {
        const unary = view.getUnary(subject) orelse return null;
        if (unary.op != .not) return null;
        negated = true;
        subject = view.unwrapTransparent(unary.operand);
    }
    if (view.getTag(subject) != .member_access) return null;
    const member = view.getMember(subject) orelse return null;
    if (member.computed != null_node or member.property != @backingInt(object.Atom.ok)) return null;
    if (view.getTag(member.object) != .identifier) return null;
    return switch (reference(view, bindings, member.object)) {
        .ordinal => |ordinal| .{ .ordinal = ordinal, .negated = negated },
        .none, .ambiguous => null,
    };
}

/// A declaration whose initializer is a call that returns a Result.
pub const Declaration = struct {
    node: NodeIndex,
    binding: ir.BindingRef,
    callee: module_facts_mod.ResultCall,
};

/// The declarations that bind a Result, in node order. A binding's ordinal is
/// its position in this order.
pub const Declarations = struct {
    view: IrView,
    facts: ?*const module_facts_mod.ModuleFacts,
    atoms: ?*context.AtomTable,
    position: usize = 0,

    pub fn next(self: *Declarations) ?Declaration {
        while (self.position < self.view.nodeCount()) {
            const node: NodeIndex = @intCast(self.position);
            self.position += 1;
            if (self.view.getTag(node) != .var_decl) continue;
            const decl = self.view.getVarDecl(node) orelse continue;
            if (decl.init == null_node) continue;
            const callee = module_facts_mod.resultCall(self.facts, self.view, self.atoms, decl.init) orelse continue;
            return .{ .node = node, .binding = decl.binding, .callee = callee };
        }
        return null;
    }
};

pub fn declarations(
    view: IrView,
    facts: ?*const module_facts_mod.ModuleFacts,
    atoms: ?*context.AtomTable,
) Declarations {
    return .{ .view = view, .facts = facts, .atoms = atoms };
}
