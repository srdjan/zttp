//! The `authenticated` property: each request that the handler does not refuse
//! passed a check of its caller.
//!
//! The reader takes the enumerated paths of a `PathGenerator` that already ran
//! and the verifier calls that the flow evaluation visited. It holds when every
//! path either has a passed check that it trusts, or returns a known status of
//! 400 or more and reaches no guarded write. It refuses on everything else, so a
//! shape that the analysis cannot read is a refusal and never a proof.
//!
//! The property says nothing about a time limit, a replay, an `aud` or `iss`
//! claim, the rights of the caller, or the content of a refusal.

const std = @import("std");
const engine = @import("zts-engine");
const path_gen = @import("path_generator.zig");
const flow_rules = @import("flow_rules.zig");
const module_facts = @import("module_facts.zig");

const ir = engine.parser.ir;
const mb = engine.module_binding;
const NodeIndex = ir.NodeIndex;
const null_node = ir.null_node;
const PathGenerator = path_gen.PathGenerator;
const VerifierCall = flow_rules.VerifierCall;
const LabelSet = mb.LabelSet;

/// Why the property does not hold.
pub const Reason = enum {
    no_check,
    not_on_path,
    key,
    payload,
    credential,
    incomplete,
    hidden_call,
    unseen_write,
    imported_write,
    request_write,
    write,
    success,
    unknown_status,

    /// The remedy that the ZTS500 suggestion prints.
    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .no_check => "the handler calls no verifier: check the caller with `jwtVerify` or `verifyWebhookSignature` in the handler function",
            .not_on_path => "no path depends on this check: bind its result to a `const` in the handler function, and return a status of 400 or more when it fails",
            .key => "the key of this check is not trusted: use `env(\"NAME\")` with a literal name that `env.public` does not list, and no fallback other than `\"\"`",
            .payload => "the payload of this check is not trusted: use `req.body ?? \"\"`, or an array `join` that contains it",
            .credential => "the credential of this check is not trusted: read it from a header of the request, with no fallback other than `\"\"`, and pass a bearer header through `parseBearer`",
            .incomplete => "the analysis does not follow every path: remove the loop, the recursion, or the `routerMatch` table from the handler",
            .hidden_call => "a function value hides a call from the analysis: call each function by its name",
            .unseen_write => "the analysis cannot place this write after a passed check: move it to a statement of the handler function",
            .imported_write => "a file that this import reaches writes, or the analysis cannot read it: do the write in the handler function after the check",
            .request_write => "this property write can change the request that the check reads: build a new value instead",
            .write => "a write runs on this path without a passed check: move it after the check",
            .success => "this path returns a status below 400 without a passed check",
            .unknown_status => "the analysis cannot read the status of this response, and no check passed before it: return a `Response` helper with a literal status",
        };
    }
};

pub const Refusal = struct {
    reason: Reason,
    /// The place in the handler file. Zero when the analysis has no place.
    line: u32 = 0,
    column: u32 = 0,
};

const Distrusted = struct { reason: Reason, node: NodeIndex };

fn at(view: ir.IrView, reason: Reason, node: NodeIndex) Refusal {
    const place = (if (node == null_node) null else view.getLoc(node)) orelse return .{ .reason = reason };
    return .{ .reason = reason, .line = place.line, .column = place.column };
}

/// Read the property for the handler function `handler`. Returns null when it
/// holds. `calls` comes from `FlowChecker.verifierCalls`. `imported` holds the
/// scan of the imported files for `CallKind.guarded`, one entry for each import
/// that is not a builtin module; a missing entry refuses.
pub fn refusal(
    allocator: std.mem.Allocator,
    generator: *PathGenerator,
    handler: NodeIndex,
    calls: []const VerifierCall,
    imported: ?[]const PathGenerator.ImportScanEntry,
) error{ OutOfMemory, InvalidIR }!?Refusal {
    const view = generator.ir_view;
    var trusted: std.ArrayList(NodeIndex) = .empty;
    defer trusted.deinit(allocator);
    var distrusted: std.ArrayList(Distrusted) = .empty;
    defer distrusted.deinit(allocator);
    for (calls) |call| {
        // The nodes of an imported module belong to another file.
        if (call.module != 0) continue;
        if (distrust(generator, handler, call)) |reason| {
            try distrusted.append(allocator, .{ .reason = reason, .node = call.node });
        } else {
            try trusted.append(allocator, call.node);
        }
    }
    if (trusted.items.len == 0) {
        if (distrusted.items.len > 0) return at(view, distrusted.items[0].reason, distrusted.items[0].node);
        return at(view, .no_check, handler);
    }

    const tests = generator.getTests();
    // A route function is a second root, and no path joins it to the handler.
    if (!generator.pathsExhaustive() or generator.route_dispatch_count > 0 or
        generator.getHandlerTests().len != tests.len)
    {
        return at(view, .incomplete, handler);
    }
    if (generator.function_value_escape or generator.handler_lower_bound) {
        const site = generator.function_value_escape_site orelse return at(view, .hidden_call, handler);
        return .{ .reason = .hidden_call, .line = site.line, .column = site.column };
    }

    const checked = for (tests) |path| {
        if (passes(path, trusted.items)) break true;
    } else false;
    if (!checked) {
        for (distrusted.items) |found| {
            for (tests) |path| if (passes(path, &.{found.node})) return at(view, found.reason, found.node);
        }
        return at(view, .not_on_path, trusted.items[0]);
    }

    var unseen: std.ArrayList(PathGenerator.UnseenCall) = .empty;
    defer unseen.deinit(allocator);
    try generator.unseenGuardedCalls(imported, &unseen);
    if (unseen.items.len > 0) {
        const first = unseen.items[0];
        const reason: Reason = if (first.imported != null) .imported_write else if (first.request_write) .request_write else .unseen_write;
        return at(view, reason, first.node);
    }

    for (tests) |path| {
        if (passes(path, trusted.items)) continue;
        for (distrusted.items) |found| {
            if (passes(path, &.{found.node})) return at(view, found.reason, found.node);
        }
        for (path.io_stubs.items) |stub| {
            if (generator.isGuardedCall(stub.call_site)) return at(view, .write, stub.call_site);
        }
        switch (path.expected_status) {
            .known => |status| if (status < 400) return at(view, .success, path.exit),
            .unknown => return at(view, .unknown_status, path.exit),
        }
    }
    return null;
}

/// Whether one of `checks` passed on `path`.
fn passes(path: path_gen.GeneratedTest, checks: []const NodeIndex) bool {
    for (path.constraints) |constraint| {
        const info = switch (constraint) {
            .result_ok, .stub_truthy => |info| info,
            .req_method, .req_method_not, .req_url, .req_url_not, .stub_falsy, .result_not_ok, .status_is => continue,
        };
        if (info.call_site == null_node) continue;
        if (std.mem.indexOfScalar(NodeIndex, checks, info.call_site) != null) return true;
    }
    return false;
}

/// Why the arguments of `call` do not make its result proof of a caller, or
/// null when they do.
fn distrust(generator: *const PathGenerator, handler: NodeIndex, call: VerifierCall) ?Reason {
    const view = generator.ir_view;
    const node = view.getCall(call.node) orelse return .key;
    const verifier = (generator.getCalleeMeta(node.callee) orelse return .key).verifies orelse return .key;
    const reader: ArgumentReader = .{ .generator = generator, .handler = handler };

    const key = argument(view, node, verifier.key_arg) orelse return .key;
    if (!reader.isSecretName(key) or call.key != LabelSet{ .secret = true }) return .key;

    if (verifier.payload_arg) |index| {
        const payload = argument(view, node, index) orelse return .payload;
        if (!reader.isSignedBody(payload)) return .payload;
    }

    const credential = argument(view, node, verifier.credential_arg) orelse return .credential;
    if (!reader.isHeader(credential)) return .credential;
    const caller: LabelSet = .{ .user_input = true, .credential = true };
    if (!call.credential.user_input or !call.credential.without(caller).isEmpty()) return .credential;
    return null;
}

fn argument(view: ir.IrView, call: ir.Node.CallExpr, index: u8) ?NodeIndex {
    if (index >= call.args_count) return null;
    // A spread moves every argument after it.
    for (0..@as(usize, index) + 1) |position| {
        const node = view.getListIndex(call.args_start, @intCast(position));
        if (view.getTag(node) == .spread) return null;
    }
    return view.getListIndex(call.args_start, index);
}

/// Reads an argument through the `const` names that lead to it.
const ArgumentReader = struct {
    generator: *const PathGenerator,
    handler: NodeIndex,

    /// The longest chain of names that the reader follows.
    const max_names = 8;

    /// The initializer behind `node`, or the parameter that the chain ends in.
    /// Null when a link is not a `const` or a parameter.
    fn follow(self: ArgumentReader, node: NodeIndex) ?NodeIndex {
        const view = self.generator.ir_view;
        const literals = self.generator.literals orelse return null;
        var current = view.unwrapTransparent(node);
        for (0..max_names) |_| {
            if ((view.getTag(current) orelse return null) != .identifier) return current;
            const binding = view.getBinding(current) orelse return null;
            switch (binding.kind) {
                .argument => return current,
                .local, .global => {
                    const init = literals.initializers.get(.{ .scope_id = binding.scope_id, .slot = binding.slot }) orelse return null;
                    if (init == null_node) return null;
                    current = view.unwrapTransparent(init);
                },
                .upvalue, .undeclared_global => return null,
            }
        }
        return null;
    }

    /// `follow`, and through one `?? ""`. Each verifier refuses an empty key
    /// and an empty credential, and an empty payload is the body of the request.
    fn followOrEmpty(self: ArgumentReader, node: NodeIndex) ?NodeIndex {
        const view = self.generator.ir_view;
        const found = self.follow(node) orelse return null;
        if (view.getTag(found) != .binary_op) return found;
        const binary = view.getBinary(found) orelse return null;
        if (binary.op != .nullish) return found;
        if ((self.string(binary.right) orelse return null).len != 0) return null;
        return self.follow(binary.left);
    }

    fn string(self: ArgumentReader, node: NodeIndex) ?[]const u8 {
        const literals = self.generator.literals orelse return null;
        return literals.string(self.generator.ir_view, node);
    }

    /// The call that `node` is, when its callee is the export `func` of `module`.
    fn exportCall(self: ArgumentReader, node: NodeIndex, module: []const u8, func: []const u8) ?ir.Node.CallExpr {
        const view = self.generator.ir_view;
        if (view.getTag(node) != .call) return null;
        const call = view.getCall(node) orelse return null;
        const meta = self.generator.getCalleeMeta(call.callee) orelse return null;
        return if (std.mem.eql(u8, meta.module, module) and std.mem.eql(u8, meta.func, func)) call else null;
    }

    /// The object of `node` when `node` reads its property `name`.
    fn propertyOwner(self: ArgumentReader, node: NodeIndex, name: []const u8) ?NodeIndex {
        const view = self.generator.ir_view;
        if (view.getTag(node) != .member_access) return null;
        const member = view.getMember(node) orelse return null;
        const property = module_facts.resolveAtomName(view, self.generator.atoms, member.property) orelse return null;
        return if (std.mem.eql(u8, property, name)) member.object else null;
    }

    /// Whether `node` is `env` with a literal name.
    fn isSecretName(self: ArgumentReader, node: NodeIndex) bool {
        const found = self.followOrEmpty(node) orelse return false;
        const call = self.exportCall(found, "env", "env") orelse return false;
        return self.string(argument(self.generator.ir_view, call, 0) orelse return false) != null;
    }

    /// Whether `node` is a header of the request, with at most one
    /// `parseBearer` around it.
    fn isHeader(self: ArgumentReader, node: NodeIndex) bool {
        const view = self.generator.ir_view;
        var found = self.followOrEmpty(node) orelse return false;
        if (self.exportCall(found, "auth", "parseBearer")) |call| {
            found = self.followOrEmpty(argument(view, call, 0) orelse return false) orelse return false;
        }
        const headers = switch (view.getTag(found) orelse return false) {
            .member_access => (view.getMember(found) orelse return false).object,
            .computed_access => blk: {
                const member = view.getMember(found) orelse return false;
                if (self.string(member.computed) == null) return false;
                break :blk member.object;
            },
            .call => blk: {
                const call = view.getCall(found) orelse return false;
                if (self.string(argument(view, call, 0) orelse return false) == null) return false;
                break :blk self.propertyOwner(call.callee, "get") orelse return false;
            },
            // exhaustive: no other expression reads a header.
            else => return false,
        };
        const owner = self.follow(headers) orelse return false;
        return self.isRequest(self.propertyOwner(owner, "headers") orelse return false);
    }

    /// Whether `node` is the request that the runtime gives the handler.
    fn isRequest(self: ArgumentReader, node: NodeIndex) bool {
        const view = self.generator.ir_view;
        const found = self.follow(node) orelse return false;
        if (view.getTag(found) != .identifier) return false;
        const read = view.getBinding(found) orelse return false;
        const function = view.getFunction(self.handler) orelse return false;
        if (function.params_count == 0) return false;
        const request = view.paramBinding(view.getListIndex(function.params_start, 0)) orelse return false;
        return read.kind == .argument and read.scope_id == request.scope_id and read.slot == request.slot;
    }

    /// Whether `node` is the request body, or an array `join` that has the body
    /// as one element.
    fn isSignedBody(self: ArgumentReader, node: NodeIndex) bool {
        if (self.isBody(node)) return true;
        const view = self.generator.ir_view;
        const found = self.follow(node) orelse return false;
        if (view.getTag(found) != .call) return false;
        const call = view.getCall(found) orelse return false;
        const joined = self.propertyOwner(call.callee, "join") orelse return false;
        if (self.string(argument(view, call, 0) orelse return false) == null) return false;
        // An array behind a name can lose the body to a later write of an element.
        const list = view.unwrapTransparent(joined);
        if (view.getTag(list) != .array_literal) return false;
        const array = view.getArray(list) orelse return false;
        var has_body = false;
        for (0..array.elements_count) |position| {
            const element = view.getListIndex(array.elements_start, @intCast(position));
            if (view.getTag(element) == .spread) return false;
            has_body = has_body or self.isBody(element);
        }
        return has_body;
    }

    /// Whether `node` is the body of the request, with an optional `?? ""`.
    fn isBody(self: ArgumentReader, node: NodeIndex) bool {
        const found = self.followOrEmpty(node) orelse return false;
        return self.isRequest(self.propertyOwner(found, "body") orelse return false);
    }
};
