//! The annotation rule of ZTS601, which the strict checker refuses by and the
//! bool and type checkers agree with.

const ir = @import("zts-engine").parser.ir;
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;
const TypeEnv = type_env_mod.TypeEnv;
const FunctionSig = type_env_mod.FunctionSig;
const null_type_idx = type_pool_mod.null_type_idx;

fn functionSigCovers(sig: ?FunctionSig, params_count: u16) bool {
    const s = sig orelse return false;
    return s.return_type != null_type_idx and s.param_count >= params_count;
}

/// Whether ZTS601 refuses the function `node`, whose data is `func`: it needs
/// an annotation and the annotation is not complete. A named function needs
/// one, and an anonymous function needs one when it annotates only some of its
/// parameters. A caller that must agree with ZTS601, such as the arithmetic
/// check that skips a parameter of a refused function, calls this function.
pub fn functionRefusedForAnnotation(
    env: ?*const TypeEnv,
    view: IrView,
    node: NodeIndex,
    func: ir.Node.FunctionExpr,
) bool {
    return functionNeedsAnnotation(env, view, node, func) and
        !hasCompleteFunctionAnnotation(env, view, node, func);
}

fn functionNeedsAnnotation(
    env_opt: ?*const TypeEnv,
    view: IrView,
    node: NodeIndex,
    func: ir.Node.FunctionExpr,
) bool {
    if (func.name_atom != 0) return true;

    // Anonymous callbacks passed to proof-relevant helpers must also be
    // annotated. v1 detects those at the call site via implicit_unknown.
    //
    // An anonymous function may carry no annotation at all, but one that
    // annotates some of its parameters has made a claim about its
    // signature, and the claim must be whole. `(a: number, b): number`
    // reads as fully typed, while a call to it is checked against the one
    // parameter that was annotated.
    const env = env_opt orelse return false;
    const reference = env.functionTypeRef(view, node) orelse return false;
    const sig = env.getFunctionSignature(reference) orelse return false;
    return sig.param_count < func.params_count;
}

fn hasCompleteFunctionAnnotation(
    env_opt: ?*const TypeEnv,
    view: IrView,
    node: NodeIndex,
    func: ir.Node.FunctionExpr,
) bool {
    const env = env_opt orelse return false;
    const reference = env.functionTypeRef(view, node) orelse return false;
    return functionSigCovers(env.getFunctionSignature(reference), func.params_count);
}

/// Whether `node` is an identifier bound to a parameter of an enclosing
/// function that ZTS601 refuses. A parameter read in its own function has
/// kind `argument` and matches the parameter by scope and slot. A read
/// from a nested function has kind `upvalue` and matches the nearest
/// enclosing function that declares a parameter of that name. A local of
/// an intermediate function that shares the name can make this skip a
/// read it need not skip; ZTS601 refuses the function either way.
/// `enclosing` holds the function nodes around `node`, outermost first.
pub fn isParameterOfRefusedFunction(
    env: ?*const TypeEnv,
    view: IrView,
    enclosing: []const NodeIndex,
    node: NodeIndex,
) bool {
    if ((view.getTag(node) orelse return false) != .identifier) return false;
    const binding = view.getBinding(node) orelse return false;
    if (binding.kind != .argument and binding.kind != .upvalue) return false;
    var depth = enclosing.len;
    while (depth > 0) {
        depth -= 1;
        const fn_node = enclosing[depth];
        const func = view.getFunction(fn_node) orelse continue;
        var i: usize = 0;
        while (i < func.params_count) : (i += 1) {
            const param = view.getListIndex(func.params_start, @intCast(i));
            const param_binding = view.paramBinding(param) orelse continue;
            const same = switch (binding.kind) {
                .argument => param_binding.scope_id == binding.scope_id and param_binding.slot == binding.slot,
                .upvalue => param_binding.name_atom == binding.name_atom,
                // exhaustive: the guard above admits only argument and upvalue bindings.
                else => false,
            };
            if (!same) continue;
            return functionRefusedForAnnotation(env, view, fn_node, func);
        }
    }
    return false;
}
