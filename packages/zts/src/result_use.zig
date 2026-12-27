//! The rules for reading a Result use that the verifier walk
//! (`handler_verifier.zig`, ZTS303) and the proof lowerer (`proof_ir.zig`,
//! `results_proved`) share. Each caller keeps its own walk and its own
//! coverage decision. Only the classification of a member, a reference, a
//! guard condition, and a declaration lives here, with the shape names of a
//! refused use.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const object = @import("zts-engine").object;
const context = @import("zts-engine").context;
const module_facts_mod = @import("module_facts.zig");

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;
const null_node = ir.null_node;

/// Which refused Result use a ZTS303 diagnostic reports. The label changes the
/// message and the repair plan. It never changes which programs are refused.
pub const ResultShape = enum {
    unchecked_value,
    unchecked_error,
    error_on_ok_path,
    unrecognized_guard,
    closure_read,
    flat_guard,
    unknown_member,
    computed_key,
    method_call,
    alias_or_reassignment,
    function_alias,
    call_argument,
    returned,
    collection_member,
    spread,
    match_subject,
    unbound_call,
    ambiguous_upvalue,
    depth_limit,
    other_use,

    pub fn asString(self: ResultShape) []const u8 {
        return @tagName(self);
    }

    pub fn message(self: ResultShape) []const u8 {
        return switch (self) {
            .unchecked_value => "result.value accessed without checking result.ok first",
            .unchecked_error => "result.error read where result.ok is not known to be false",
            .error_on_ok_path => "result.error read on a path where result.ok is true",
            .unrecognized_guard => "result.value read after a check that the proof does not recognize",
            .closure_read => "a closure reads a Result without its own ok check",
            .flat_guard => "a Result is read inside an assert, throw, switch, or try statement without a check before it",
            .unknown_member => "a Result member other than ok, value, error, errors, or unwrap is read",
            .computed_key => "a Result is read with a computed key that is not a string literal",
            .method_call => "a method is called on a Result binding",
            .alias_or_reassignment => "a Result is copied or reassigned",
            .function_alias => "a Result function is named without a call",
            .call_argument => "a Result is passed as a call argument",
            .returned => "a Result is returned from a function",
            .collection_member => "a Result is stored in an object or an array",
            .spread => "a Result is spread",
            .match_subject => "match is used on a Result",
            .unbound_call => "a Result call is used without a const binding",
            .ambiguous_upvalue => "a captured name matches two Result bindings",
            .depth_limit => "an expression is too deep to check for Result use",
            .other_use => "a Result is used in a way that the proof does not model",
        };
    }

    pub fn help(self: ResultShape) []const u8 {
        return switch (self) {
            .unchecked_value => "check result.ok before accessing result.value:\n           if (result.ok) { ... result.value ... }",
            .unchecked_error => "read result.error after if (!result.ok), or write result.error ?? fallback",
            .error_on_ok_path => "result.error is undefined when ok is true: read it after if (result.ok) { return ...; }, or write result.error ?? fallback",
            .unrecognized_guard => "use exactly if (result.ok) or if (!result.ok) on the const bound to the Result call: === true, isOk(), isErr(), and match are not checks",
            .closure_read => "a check outside a closure does not reach it: check result.ok inside the closure before the read",
            .flat_guard => "a check inside such a statement covers nothing: check result.ok in an if statement before the statement",
            .unknown_member => "read only result.ok, result.value, result.error, or result.errors",
            .computed_key => "use result.ok, result.value, or result.error as a plain member read",
            .method_call => "a Result has no methods: use if (result.ok) or if (!result.ok), then read result.value or result.error",
            .alias_or_reassignment => "keep each Result in the one const bound to its call: check result.ok, then copy result.value",
            .function_alias => "call the Result function directly: const result = fn(...)",
            .call_argument => "check result.ok, then pass result.value: pass the Result itself only to a zttp:result function that takes a Result",
            .returned => "check result.ok, then return result.value or a Response",
            .collection_member => "check result.ok, then store result.value",
            .spread => "check result.ok, then spread result.value",
            .match_subject => "use if (!result.ok) { return ...; } and then read result.value",
            .unbound_call => "bind the call to a const, then check its ok: const r = call(...); if (!r.ok) { return ...; }",
            .ambiguous_upvalue => "give each Result binding in the file a unique name",
            .depth_limit => "split the expression into const bindings",
            .other_use => "use a Result only through result.ok, result.value, result.error, and result.errors",
        };
    }
};

/// The field of a Result that a member read names.
pub const MemberKind = enum { ok, value, unwrap, @"error", errors, other };

/// The field that `member` names. A computed key counts only as a string
/// literal. Any other computed key is `other`.
pub fn memberKind(view: IrView, member: ir.Node.MemberExpr) MemberKind {
    if (member.computed != null_node) {
        const name = view.getStringLiteral(member.computed) orelse return .other;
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
