//! Read executable bytecode from the Zig module emitted by `zts compile`.
const std = @import("std");
const framed_hash = @import("zts").framed_hash;
const Ast = std.zig.Ast;
const Node = Ast.Node.Index;

pub const Digest = [64]u8;

pub fn executable(entry: []const u8, dependencies: []const []const u8) Digest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(entry);
    for (dependencies) |dependency| {
        framed_hash.frameWithEndian(&hasher, dependency, .little);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

pub fn compiled(allocator: std.mem.Allocator, source: []const u8) !Digest {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const terminated = try a.dupeSentinel(u8, source, 0);
    const tree = try Ast.parse(a, terminated, .{});
    if (tree.errors.len != 0) return error.InvalidBytecodeModule;

    var entry: ?Node = null;
    var count: ?u16 = null;
    var references: ?Node = null;
    var declarations: std.StringHashMapUnmanaged(Node) = .empty;
    for (tree.rootDecls()) |node| {
        const variable = tree.fullVarDecl(node) orelse continue;
        const name = tree.tokenSlice(variable.ast.mut_token + 1);
        if (!std.mem.eql(u8, name, "bytecode") and !std.mem.startsWith(u8, name, "dep_")) continue;
        if (tree.tokenTag(variable.ast.mut_token) != .keyword_const) return error.InvalidBytecodeModule;
        const value = variable.ast.init_node.unwrap() orelse return error.InvalidBytecodeModule;
        const is_public = variable.visib_token != null;
        const declared_type = variable.ast.type_node.unwrap();
        if (std.mem.eql(u8, name, "dep_count")) {
            const type_node = declared_type orelse return error.InvalidBytecodeModule;
            if (!is_public or count != null or !std.mem.eql(u8, tree.getNodeSource(type_node), "u16")) return error.InvalidBytecodeModule;
            if (tree.nodeTag(value) != .number_literal) return error.InvalidBytecodeModule;
            count = std.fmt.parseInt(u16, tree.getNodeSource(value), 10) catch return error.InvalidBytecodeModule;
        } else if (std.mem.eql(u8, name, "bytecode")) {
            if (!is_public or entry != null or declared_type != null) return error.InvalidBytecodeModule;
            entry = value;
        } else if (std.mem.eql(u8, name, "dep_bytecodes")) {
            if (!is_public or references != null or declared_type != null) return error.InvalidBytecodeModule;
            references = value;
        } else {
            if (is_public or declared_type != null) return error.InvalidBytecodeModule;
            const dependency = try declarations.getOrPut(a, name);
            if (dependency.found_existing) return error.InvalidBytecodeModule;
            dependency.value_ptr.* = value;
        }
    }

    const dependency_count = count orelse return error.InvalidBytecodeModule;
    var buffer: [2]Node = undefined;
    const ordered = try arrayElements(tree, &buffer, references orelse return error.InvalidBytecodeModule, "[_][]const u8");
    if (ordered.len != dependency_count or declarations.count() != dependency_count) return error.InvalidBytecodeModule;
    const entry_bytes = try byteArray(a, tree, entry orelse return error.InvalidBytecodeModule);
    const dependencies = try a.alloc([]const u8, dependency_count);
    for (ordered, dependencies) |reference, *dependency| {
        if (tree.nodeTag(reference) != .address_of) return error.InvalidBytecodeModule;
        const symbol = tree.nodeData(reference).node;
        if (tree.nodeTag(symbol) != .identifier) return error.InvalidBytecodeModule;
        const declaration = declarations.fetchRemove(tree.getNodeSource(symbol)) orelse return error.InvalidBytecodeModule;
        dependency.* = try byteArray(a, tree, declaration.value);
    }
    return executable(entry_bytes, dependencies);
}

fn arrayElements(tree: Ast, buffer: *[2]Node, node: Node, expected_type: []const u8) ![]const Node {
    if (tree.fullArrayInit(buffer, node)) |array| {
        const type_node = array.ast.type_expr.unwrap() orelse return error.InvalidBytecodeModule;
        if (!std.mem.eql(u8, tree.getNodeSource(type_node), expected_type)) return error.InvalidBytecodeModule;
        return array.ast.elements;
    }
    // Zig parses an empty typed initializer as a struct initializer.
    const empty = tree.fullStructInit(buffer, node) orelse return error.InvalidBytecodeModule;
    const type_node = empty.ast.type_expr.unwrap() orelse return error.InvalidBytecodeModule;
    if (empty.ast.fields.len != 0 or !std.mem.eql(u8, tree.getNodeSource(type_node), expected_type)) return error.InvalidBytecodeModule;
    return &.{};
}

fn byteArray(allocator: std.mem.Allocator, tree: Ast, node: Node) ![]const u8 {
    var buffer: [2]Node = undefined;
    const elements = try arrayElements(tree, &buffer, node, "[_]u8");
    if (elements.len == 0) return error.InvalidBytecodeModule;
    const bytes = try allocator.alloc(u8, elements.len);
    errdefer allocator.free(bytes);
    for (elements, bytes) |element, *byte| {
        if (tree.nodeTag(element) != .number_literal) return error.InvalidBytecodeModule;
        const literal = tree.getNodeSource(element);
        if (literal.len != 4 or !std.mem.startsWith(u8, literal, "0x")) return error.InvalidBytecodeModule;
        const high = std.fmt.charToDigit(literal[2], 16) catch return error.InvalidBytecodeModule;
        const low = std.fmt.charToDigit(literal[3], 16) catch return error.InvalidBytecodeModule;
        byte.* = high * 16 + low;
    }
    return bytes;
}

const two_dependencies =
    \\pub const bytecode = [_]u8{ 0xff, 0x00, };
    \\pub const dep_count: u16 = 2;
    \\const dep_0 = [_]u8{ 0xa1, 0x02, };
    \\const dep_1 = [_]u8{ 0xb3, };
    \\
;

test "compiled digest follows the dependency references" {
    const forward = two_dependencies ++ "pub const dep_bytecodes = [_][]const u8{ &dep_0, &dep_1, };";
    const reverse = two_dependencies ++ "pub const dep_bytecodes = [_][]const u8{ &dep_1, &dep_0, };";
    const forward_digest = "55f7588cfae8f46a600e0ddb4cf55ee2add0da54ce44d0b5a21f44a05820688e";
    const reverse_digest = "9603ac8f3f680880fffb96ec4151afa0ac880df0b68862115b9c2a74ad6a4764";
    try std.testing.expectEqualStrings(forward_digest, &(try compiled(std.testing.allocator, forward)));
    try std.testing.expectEqualStrings(reverse_digest, &(try compiled(std.testing.allocator, reverse)));
    try std.testing.expectEqualStrings(reverse_digest, &executable(&.{ 0xff, 0x00 }, &.{ &.{0xb3}, &.{ 0xa1, 0x02 } }));
}

const no_dependencies =
    \\pub const dep_count: u16 = 0;
    \\pub const dep_bytecodes = [_][]const u8{};
    \\
;

test "compiled digest without dependencies hashes the entry bytes" {
    const source = no_dependencies ++ "pub const bytecode = [_]u8{ 0xff, 0x00, };";
    const digest = try compiled(std.testing.allocator, source);
    try std.testing.expectEqualStrings("ea5dbf9596d187e9500f23e9a680109475341cf4e81f7e043f7d97152c10772f", &digest);
}

test "compiled digest refuses malformed byte arrays" {
    const out_of_range = no_dependencies ++ "pub const bytecode = [_]u8{ 0x100, };";
    const wrong_type = no_dependencies ++ "pub const bytecode = [_]u16{ 0xff, };";
    const invalid_digit = no_dependencies ++ "pub const bytecode = [_]u8{ 0xfg, };";
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, out_of_range));
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, wrong_type));
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, invalid_digit));
}

test "compiled digest refuses mismatched dependency inventories" {
    const missing = two_dependencies ++ "pub const dep_bytecodes = [_][]const u8{ &dep_0, };";
    const duplicate = two_dependencies ++ "pub const dep_bytecodes = [_][]const u8{ &dep_0, &dep_0, };";
    const unknown = two_dependencies ++ "pub const dep_bytecodes = [_][]const u8{ &dep_0, &dep_2, };";
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, missing));
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, duplicate));
    try std.testing.expectError(error.InvalidBytecodeModule, compiled(std.testing.allocator, unknown));
}
