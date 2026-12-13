//! Compare the frontend inputs to single-file analysis on the parity corpus.

const std = @import("std");
const zts = @import("zts");

const Coverage = enum { handler, helper, graph };

pub fn compare(allocator: std.mem.Allocator, source: []const u8, path: []const u8) !Coverage {
    // Use the same owning parser setup and preparation order as compileHandler.
    var compile_atoms = zts.AtomTable.init(allocator);
    defer compile_atoms.deinit();
    var compile = try zts.parser.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer compile.deinit();
    compile.setAtomTable(&compile_atoms);
    const root = switch (try compile.parseAdmission()) {
        .accepted => |accepted| accepted,
        else => return error.CompileAdmissionRefused,
    };
    const view = zts.IrView.fromIRStore(&compile.nodes, &compile.constants);
    if (try zts.refuseUndeclaredTypes(allocator, &compile, &compile_atoms, source, view, root)) {
        return error.CompileTypeNamesRefused;
    }
    try zts.parser.markIntrinsicValidationRequirement(allocator, &compile, &compile_atoms);
    if (zts.pipeline.hasFileImports(view, &compile.type_store)) return .graph;
    try compile.type_store.validateRuntimeOwners(allocator, view);
    const handler = zts.findHandlerFunction(view, root) orelse return .helper;
    const compiled = zts.pipeline.ParsedModule.fromAdmittedParser(&compile, root, &compile_atoms, path);

    var check: zts.DirectCheckSource = undefined;
    try check.initInPlace(allocator, allocator, source, path);
    defer check.deinit();
    const collected = zts.parsedModuleFromDirectCheck(&check) orelse {
        std.debug.print("check admission: {s}\n", .{@tagName(check.outcome().*)});
        return error.CollectingAdmissionRefused;
    };

    try match("source bytes", compile.source, check.source);
    try match("source path", path, check.path);
    try match("program root", compiled.root, collected.root);
    try match("handler", @as(?zts.parser.NodeIndex, handler), zts.findHandlerFunction(collected.ir_view, collected.root));
    try matchFields("IR", &compile.nodes, &check.parser.nodes);
    try matchFields("type store", &compile.type_store, &check.parser.type_store);
    try matchConstants(&compile.constants, &check.parser.constants);
    try matchAtoms(&compile_atoms, &check.atoms);
    try matchScopes(&compile.scopes, &check.parser.scopes);
    try matchFacts(allocator, compiled, collected);
    return .handler;
}

fn match(label: []const u8, expected: anytype, actual: @TypeOf(expected)) !void {
    std.testing.expectEqualDeep(expected, actual) catch {
        std.debug.print("check admission differs in {s}\n", .{label});
        return error.AdmissionChanged;
    };
}

// Compare initialized records and the elements of their lists. The allocator
// and list capacity are storage details. Deep equality reads fields and the
// active member of a tagged union, so it does not read padding.
fn matchFields(comptime label: []const u8, expected: anytype, actual: @TypeOf(expected)) !void {
    inline for (@typeInfo(@TypeOf(expected.*)).@"struct".field_names) |field| {
        if (comptime std.mem.eql(u8, field, "allocator")) continue;
        const lhs = @field(expected, field);
        const rhs = @field(actual, field);
        const name = label ++ "." ++ field;
        if (comptime @typeInfo(@TypeOf(lhs)) == .@"struct" and @hasField(@TypeOf(lhs), "items")) {
            try match(name, lhs.items, rhs.items);
        } else {
            try match(name, lhs, rhs);
        }
    }
}

fn matchConstants(expected: *const zts.parser.ConstantPool, actual: *const zts.parser.ConstantPool) !void {
    try match("string constants", expected.strings.items, actual.strings.items);
    try match("float count", expected.floats.items.len, actual.floats.items.len);
    for (expected.floats.items, actual.floats.items) |lhs, rhs| {
        try match("float bits", @as(u64, @bitCast(lhs)), @as(u64, @bitCast(rhs)));
    }
}

fn matchAtoms(expected: *zts.AtomTable, actual: *zts.AtomTable) !void {
    try match("atom count", expected.count(), actual.count());
    try match("reverse atom count", expected.reverse.count(), actual.reverse.count());
    try match("next atom ID", expected.next_id, actual.next_id);
    var atoms = expected.reverse.iterator();
    while (atoms.next()) |entry| {
        const id = entry.key_ptr.*;
        const name = entry.value_ptr.*;
        try match("atom name", @as(?[]const u8, name), actual.getName(id));
        try match("atom ID", @as(?zts.Atom, id), actual.strings.get(name));
    }
}

fn matchScopes(expected: *const zts.parser.ScopeAnalyzer, actual: *const zts.parser.ScopeAnalyzer) !void {
    try match("current scope", expected.current_scope, actual.current_scope);
    try match("next scope ID", expected.next_scope_id, actual.next_scope_id);
    try match("newest declarations", expected.newest_declaration.items, actual.newest_declaration.items);
    try match("scope count", expected.scopes.items.len, actual.scopes.items.len);
    for (expected.scopes.items, actual.scopes.items) |*lhs, *rhs| {
        try matchFields("scope", lhs, rhs);
    }
}

fn matchFacts(allocator: std.mem.Allocator, expected: zts.pipeline.ParsedModule, actual: zts.pipeline.ParsedModule) !void {
    var lhs = try zts.pipeline.buildModuleFacts(allocator, expected, null);
    defer lhs.deinit();
    var rhs = try zts.pipeline.buildModuleFacts(allocator, actual, null);
    defer rhs.deinit();
    try match("import slots", lhs.imports.items, rhs.imports.items);
    try match("virtual modules", lhs.modules.items, rhs.modules.items);
    try match("builtin bindings", lhs.generic_bindings.items, rhs.generic_bindings.items);
    try match("extension bindings", lhs.extension_bindings.items, rhs.extension_bindings.items);
    try match("import function count", lhs.functions.items.len, rhs.functions.items.len);
    for (lhs.functions.items, rhs.functions.items) |*left, *right| {
        try matchFields("import functions", left, right);
    }
}
