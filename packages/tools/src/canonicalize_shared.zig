//! What the rewriter in `canonicalize.zig` and the legacy migration in
//! `canonicalize_legacy.zig` both read.

const std = @import("std");
const zts = @import("zts");
const precompile = @import("precompile.zig");
const precompile_imports = @import("precompile_imports.zig");

/// The inputs that every analysis of one file's candidate sources shares.
pub const CheckContext = struct {
    virtual_path: []const u8,
    sql_schema_path: ?[]const u8,
    policy_source: ?[]const u8,
    import_reader: ?precompile_imports.ImportReader,

    pub fn run(
        self: CheckContext,
        allocator: std.mem.Allocator,
        source: []const u8,
        observer: ?precompile.AnalysisObserver,
    ) !precompile.CheckResult {
        return precompile.runCheckOnlyFromSourceWithOptions(allocator, source, self.virtual_path, .{
            .sql_schema_path = self.sql_schema_path,
            .policy_source = self.policy_source,
            .json_mode = true,
            .import_reader = self.import_reader,
            .analysis_observer = observer,
        });
    }
};

pub const MigrationParseAuthority = struct {
    ir_view: zts.IrView,
    atoms: *zts.AtomTable,
    scopes: *const zts.parser.ScopeAnalyzer,
    type_store: *const zts.parser.type_syntax.Store,
};

pub fn resolvedCoreAlias(
    capabilities: MigrationParseAuthority,
    export_name: []const u8,
    type_only: bool,
) ?[]const u8 {
    if (type_only) {
        for (capabilities.type_store.type_only_modules.items) |module| {
            if (module.kind != .import_type) continue;
            const specifier = capabilities.type_store.typeOnlySpecifier(module) orelse continue;
            if (!std.mem.eql(u8, specifier, "zttp:core")) continue;
            for (capabilities.type_store.typeOnlyBindings(module)) |binding| {
                if (std.mem.eql(u8, binding.imported_span.text(capabilities.type_store.source), export_name)) {
                    return binding.local_span.text(capabilities.type_store.source);
                }
            }
        }
        return null;
    }
    for (0..capabilities.ir_view.nodeCount()) |index| {
        const node: zts.parser.NodeIndex = @intCast(index);
        if (capabilities.ir_view.getTag(node) != .import_decl) continue;
        const declaration = capabilities.ir_view.getImportDecl(node) orelse continue;
        const module = capabilities.ir_view.getString(declaration.module_idx) orelse continue;
        if (!std.mem.eql(u8, module, "zttp:core")) continue;
        for (0..declaration.specifiers_count) |offset| {
            const specifier_node = capabilities.ir_view.getListIndex(declaration.specifiers_start, @intCast(offset));
            const specifier = capabilities.ir_view.getImportSpec(specifier_node) orelse continue;
            const imported = capabilities.atoms.getName(@fromBackingInt(@intCast(specifier.imported_atom))) orelse continue;
            if (!std.mem.eql(u8, imported, export_name)) continue;
            return capabilities.atoms.getName(@fromBackingInt(@intCast(specifier.local_binding.name_atom)));
        }
    }
    return null;
}

pub fn hasParsedBinding(capabilities: MigrationParseAuthority, name: []const u8) bool {
    for (capabilities.scopes.scopes.items) |scope| {
        for (scope.bindings.items) |binding| {
            if (std.mem.eql(u8, binding.name, name)) return true;
        }
    }
    return false;
}

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

pub fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}
