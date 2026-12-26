//! The one-pass migration of legacy declarations, assertions, match forms, and
//! implicit nominal initializers into the current source profile.
//! `packages/zts/src/legacy_migration.zig` validates each batch on its own, so
//! this file shares no code with it.

const std = @import("std");
const zts = @import("zts");
const precompile = @import("precompile.zig");
const precompile_imports = @import("precompile_imports.zig");
const shared = @import("canonicalize_shared.zig");
const repairPolicy = zts.RepairPolicy;
const RepairIntent = zts.RepairIntent;
const CheckContext = shared.CheckContext;
const MigrationParseAuthority = shared.MigrationParseAuthority;
const resolvedCoreAlias = shared.resolvedCoreAlias;
const hasParsedBinding = shared.hasParsedBinding;
const isIdentStart = shared.isIdentStart;
const isIdentByte = shared.isIdentByte;

const LegacyBatchEdit = struct {
    start: usize,
    end: usize,
    replacement: []u8,
    intent: RepairIntent,
};

const LegacyBatch = struct {
    source: []u8,
    intents: std.ArrayListUnmanaged(RepairIntent) = .empty,
    check: precompile.CheckResult,

    pub fn deinit(self: *LegacyBatch, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        self.intents.deinit(allocator);
        self.check.deinit(allocator);
        self.* = undefined;
    }
};

pub const LegacyMigrationOutcome = union(enum) {
    no_forms: ?precompile.CheckResult,
    refused,
    migrated: LegacyBatch,
};

const TypedMigrationCapture = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    evidence: std.ArrayListUnmanaged(repairPolicy.MigrationTypedDiagnosticEvidence) = .empty,

    fn deinit(self: *TypedMigrationCapture) void {
        for (self.evidence.items) |item| {
            self.allocator.free(item.nominal_name);
            if (item.brand_name) |brand_name| self.allocator.free(brand_name);
            self.allocator.free(item.module_path);
        }
        self.evidence.deinit(self.allocator);
    }

    fn observe(raw: *anyopaque, analysis: precompile.AnalysisView) error{OutOfMemory}!void {
        const self: *TypedMigrationCapture = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, analysis.source, self.source)) return;
        const digest = repairPolicy.migrationSourceDigest(self.source);
        for (analysis.type_diagnostics) |diagnostic| {
            const nominal = diagnostic.nominal_migration orelse continue;
            var retained: ?zts.parser.type_syntax.LegacyNominalInitializer = null;
            for (analysis.type_store.legacy_nominal_initializers.items) |record| {
                if (record.declaration == nominal.declaration) retained = record;
            }
            const record = retained orelse continue;
            const location = analysis.ir_view.getLoc(nominal.declaration) orelse continue;
            const nominal_name = try self.allocator.dupe(u8, nominal.nominal_name);
            errdefer self.allocator.free(nominal_name);
            const brand_name = if (nominal.brand_name) |name| try self.allocator.dupe(u8, name) else null;
            errdefer if (brand_name) |name| self.allocator.free(name);
            const module_path = try self.allocator.dupe(u8, nominal.module_path);
            errdefer self.allocator.free(module_path);
            try self.evidence.append(self.allocator, .{
                .code = "ZTS200",
                .intent = .wrap_implicit_nominal_initializer,
                .line = location.line,
                .start_offset = record.initializer_span.start,
                .end_offset = record.initializer_span.end,
                .source_digest = digest,
                .declaration_span = record.declaration_span,
                .binding_span = record.binding_span,
                .annotation_span = record.annotation_span,
                .initializer_span = record.initializer_span,
                .nominal_name = nominal_name,
                .brand_name = brand_name,
                .module_path = module_path,
                .nominal_declaration_start = nominal.nominal_declaration_start,
                .base = nominal.base,
            });
        }
    }

    fn observer(self: *TypedMigrationCapture) precompile.AnalysisObserver {
        return .{ .context = self, .on_analysis = observe };
    }
};

const MigrationValidationCapture = struct {
    allocator: std.mem.Allocator,
    original_source: []const u8,
    original_ir_view: zts.IrView,
    original_atoms: *zts.AtomTable,
    original_scopes: *const zts.parser.ScopeAnalyzer,
    original_store: *const zts.parser.type_syntax.Store,
    declarations: []const zts.parser.type_syntax.Declaration,
    asserts: []const zts.parser.type_syntax.LegacyAssertRepair,
    matches: []const zts.parser.type_syntax.LegacyMatchRepair,
    match_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    typed_source: []const u8,
    typed_diagnostics: []const repairPolicy.MigrationTypedDiagnosticEvidence,
    candidate_source: []const u8,
    intents: []const RepairIntent,
    observed: bool = false,
    validated: bool = false,

    fn observe(raw: *anyopaque, analysis: precompile.AnalysisView) error{OutOfMemory}!void {
        const self: *MigrationValidationCapture = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, analysis.source, self.candidate_source)) return;
        self.observed = true;
        const input = repairPolicy.MigrationSourceInput{
            .original = .{
                .source = self.original_source,
                .ir_view = self.original_ir_view,
                .atoms = self.original_atoms,
                .scopes = self.original_scopes,
                .type_store = self.original_store,
                .declarations = self.declarations,
                .asserts = self.asserts,
                .matches = self.matches,
                .match_arms = self.match_arms,
            },
            .typed_source = self.typed_source,
            .typed_diagnostics = self.typed_diagnostics,
            .candidate = .{
                .module_path = analysis.module_path,
                .source = analysis.source,
                .ir_view = analysis.ir_view,
                .atoms = analysis.atoms,
                .scopes = analysis.scopes,
                .type_store = analysis.type_store,
                .module_facts = analysis.module_facts,
                .type_env = analysis.type_env,
            },
        };
        const requested = if (self.intents.len > 0) self.intents[0] else return;
        self.validated = switch (try repairPolicy.validateMigrationApplication(
            self.allocator,
            requested,
            self.original_source,
            self.candidate_source,
            input,
        )) {
            .equivalent => true,
            else => false,
        };
    }

    fn observer(self: *MigrationValidationCapture) precompile.AnalysisObserver {
        return .{ .context = self, .on_analysis = observe };
    }
};

const PatternBinding = struct {
    name: []u8,
    path: []u8,
};

const PatternMigration = struct {
    text: []u8,
    bindings: std.ArrayListUnmanaged(PatternBinding) = .empty,

    fn deinit(self: *PatternMigration, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        for (self.bindings.items) |binding| {
            allocator.free(binding.name);
            allocator.free(binding.path);
        }
        self.bindings.deinit(allocator);
        self.* = undefined;
    }
};

fn appendPatternBinding(
    allocator: std.mem.Allocator,
    bindings: *std.ArrayListUnmanaged(PatternBinding),
    name: []const u8,
    path: []const u8,
) !void {
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    try bindings.append(allocator, .{ .name = owned_name, .path = owned_path });
}

fn simpleIdentifier(text: []const u8) bool {
    if (text.len == 0 or !isIdentStart(text[0])) return false;
    for (text[1..]) |c| if (!isIdentByte(c)) return false;
    return true;
}

fn patternFieldPath(allocator: std.mem.Allocator, base: []const u8, key: []const u8) ![]u8 {
    if (simpleIdentifier(key)) return allocator.print("{s}.{s}", .{ base, key });
    return allocator.print("{s}[{s}]", .{ base, key });
}

fn hasModuleParsedBinding(capabilities: MigrationParseAuthority, name: []const u8) bool {
    if (capabilities.scopes.scopes.items.len == 0) return false;
    for (capabilities.scopes.scopes.items[0].bindings.items) |binding| {
        if (std.mem.eql(u8, binding.name, name)) return true;
    }
    return false;
}

fn nodeSource(source: []const u8, view: zts.IrView, node: zts.parser.NodeIndex) ?[]const u8 {
    const location = view.getLoc(node) orelse return null;
    const span = location.span();
    if (span.start > span.end or span.end > source.len) return null;
    return source[span.start..span.end];
}

const PatternDescriptor = struct {
    alias: []const u8,
    used: bool = false,
};

fn appendStructuredPattern(
    allocator: std.mem.Allocator,
    output: *std.ArrayListUnmanaged(u8),
    bindings: *std.ArrayListUnmanaged(PatternBinding),
    capabilities: MigrationParseAuthority,
    node: zts.parser.NodeIndex,
    path: []const u8,
    descriptor: *PatternDescriptor,
) !void {
    const view = capabilities.ir_view;
    switch (view.getTag(node) orelse return error.UnsupportedRefactor) {
        .match_pattern => {
            const object = view.getMatchPattern(node) orelse return error.UnsupportedRefactor;
            try output.appendSlice(allocator, "{ ");
            var emitted = false;
            for (0..object.props_count) |offset| {
                const property_node = view.getListIndex(object.props_start, @intCast(offset));
                const property = view.getProperty(property_node) orelse return error.UnsupportedRefactor;
                const key = nodeSource(capabilities.type_store.source, view, property.key) orelse return error.UnsupportedRefactor;
                const field_path = try patternFieldPath(allocator, path, key);
                defer allocator.free(field_path);
                if (view.getTag(property.value) == .identifier) {
                    const binding = view.getBinding(property.value) orelse return error.UnsupportedRefactor;
                    const binding_name = capabilities.atoms.getName(@fromBackingInt(@intCast(binding.name_atom))) orelse return error.UnsupportedRefactor;
                    try appendPatternBinding(allocator, bindings, binding_name, field_path);
                    continue;
                }
                if (emitted) try output.appendSlice(allocator, ", ");
                emitted = true;
                try output.print(allocator, "{s}: ", .{key});
                if (property.value == zts.parser.null_node) {
                    descriptor.used = true;
                    try output.print(allocator, "{s}.present", .{descriptor.alias});
                } else {
                    try appendStructuredPattern(allocator, output, bindings, capabilities, property.value, field_path, descriptor);
                }
            }
            try output.appendSlice(allocator, " }");
        },
        .array_pattern => {
            const array = view.getArray(node) orelse return error.UnsupportedRefactor;
            try output.append(allocator, '[');
            for (0..array.elements_count) |offset| {
                if (offset > 0) try output.appendSlice(allocator, ", ");
                const element = view.getListIndex(array.elements_start, @intCast(offset));
                if (element == zts.parser.null_node) {
                    descriptor.used = true;
                    try output.print(allocator, "{s}.any", .{descriptor.alias});
                } else {
                    const item_path = try allocator.print("{s}[{d}]", .{ path, offset });
                    defer allocator.free(item_path);
                    try appendStructuredPattern(allocator, output, bindings, capabilities, element, item_path, descriptor);
                }
            }
            try output.append(allocator, ']');
        },
        .match_type_test => {
            const test_kind = (view.getMatchTypeTest(node) orelse return error.UnsupportedRefactor).kind;
            const name = switch (test_kind) {
                .boolean => "boolean",
                .number => "number",
                .string => "string",
                .array => "array",
                .dict => "Dict",
                .bytes => "Bytes",
            };
            descriptor.used = true;
            try output.print(allocator, "{s}.{s}", .{ descriptor.alias, name });
        },
        .lit_int, .lit_float, .lit_string, .lit_bool, .lit_null, .lit_undefined => {
            try output.appendSlice(allocator, nodeSource(capabilities.type_store.source, view, node) orelse return error.UnsupportedRefactor);
        },
        else => return error.UnsupportedRefactor,
    }
}

fn freshCallbackName(
    allocator: std.mem.Allocator,
    capabilities: MigrationParseAuthority,
    next_suffix: *usize,
) ![]u8 {
    while (true) {
        const suffix = next_suffix.*;
        next_suffix.* += 1;
        const name = if (suffix == 1)
            try allocator.dupe(u8, "matchValue")
        else
            try allocator.print("matchValue{d}", .{suffix});
        if (!hasParsedBinding(capabilities, name)) return name;
        allocator.free(name);
    }
}

fn appendLegacyMatchReplacement(
    allocator: std.mem.Allocator,
    source: []const u8,
    all_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    record: zts.parser.type_syntax.LegacyMatchRepair,
    match_alias: []const u8,
    descriptor: *PatternDescriptor,
    capabilities: MigrationParseAuthority,
    next_callback_suffix: *usize,
) anyerror![]u8 {
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.print(allocator, "{s}({s})", .{ match_alias, record.subject_span.text(source) });
    var default_body: ?[]u8 = null;
    defer if (default_body) |body| allocator.free(body);
    const arms_start: usize = record.arms.start;
    const arms_end = arms_start + record.arms.count;
    if (arms_end > all_arms.len) return error.UnsupportedRefactor;
    for (all_arms[arms_start..arms_end]) |arm| {
        if (arm.pattern_span == null) {
            default_body = try renderNestedMatches(allocator, source, all_arms, arm.body_span, match_alias, descriptor, capabilities, next_callback_suffix);
            continue;
        }
        var pattern = PatternMigration{ .text = &.{} };
        defer pattern.deinit(allocator);
        var pattern_output: std.ArrayListUnmanaged(u8) = .empty;
        errdefer pattern_output.deinit(allocator);
        const callback_name = try freshCallbackName(allocator, capabilities, next_callback_suffix);
        defer allocator.free(callback_name);
        try appendStructuredPattern(allocator, &pattern_output, &pattern.bindings, capabilities, arm.pattern_node, callback_name, descriptor);
        pattern.text = try pattern_output.toOwnedSlice(allocator);
        try output.print(allocator, ".with({s}, ", .{pattern.text});
        const body = try renderNestedMatches(allocator, source, all_arms, arm.body_span, match_alias, descriptor, capabilities, next_callback_suffix);
        defer allocator.free(body);
        if (pattern.bindings.items.len == 0) {
            try output.print(allocator, "() => {s})", .{body});
        } else {
            try output.print(allocator, "({s}) => {{ ", .{callback_name});
            for (pattern.bindings.items) |binding| {
                try output.print(allocator, "const {s} = {s}; ", .{ binding.name, binding.path });
            }
            try output.print(allocator, "return {s}; }})", .{body});
        }
    }
    if (default_body) |body| {
        try output.print(allocator, ".otherwise(() => {s})", .{body});
    } else {
        try output.appendSlice(allocator, ".exhaustive()");
    }
    return output.toOwnedSlice(allocator);
}

fn renderNestedMatches(
    allocator: std.mem.Allocator,
    source: []const u8,
    all_arms: []const zts.parser.type_syntax.LegacyMatchArmRepair,
    span: zts.parser.type_syntax.Span,
    match_alias: []const u8,
    descriptor: *PatternDescriptor,
    capabilities: MigrationParseAuthority,
    next_callback_suffix: *usize,
) anyerror![]u8 {
    var edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (edits.items) |edit| allocator.free(edit.replacement);
        edits.deinit(allocator);
    }
    for (capabilities.type_store.legacy_match_repairs.items, 0..) |record, record_index| {
        if (record.full_span.start < span.start or record.full_span.end > span.end) continue;
        var nested_in_other = false;
        for (capabilities.type_store.legacy_match_repairs.items, 0..) |other, other_index| {
            if (record_index == other_index) continue;
            if (other.full_span.start >= span.start and other.full_span.end <= span.end and
                other.full_span.start <= record.full_span.start and record.full_span.end <= other.full_span.end)
            {
                nested_in_other = true;
                break;
            }
        }
        if (nested_in_other) continue;
        try edits.append(allocator, .{
            .start = record.full_span.start - span.start,
            .end = record.full_span.end - span.start,
            .replacement = try appendLegacyMatchReplacement(
                allocator,
                source,
                all_arms,
                record,
                match_alias,
                descriptor,
                capabilities,
                next_callback_suffix,
            ),
            .intent = .replace_legacy_match,
        });
    }
    const raw = span.text(source);
    if (edits.items.len == 0) return allocator.dupe(u8, std.mem.trim(u8, raw, " \t\r"));
    const rendered = try applyLegacyBatchEdits(allocator, raw, edits.items, "");
    defer allocator.free(rendered);
    return allocator.dupe(u8, std.mem.trim(u8, rendered, " \t\r"));
}

fn applyLegacyBatchEdits(
    allocator: std.mem.Allocator,
    source: []const u8,
    edits: []LegacyBatchEdit,
    prefix: []const u8,
) ![]u8 {
    std.mem.sort(LegacyBatchEdit, edits, {}, struct {
        fn lessThan(_: void, a: LegacyBatchEdit, b: LegacyBatchEdit) bool {
            return a.start < b.start;
        }
    }.lessThan);
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, prefix);
    var cursor: usize = 0;
    for (edits) |edit| {
        if (edit.start < cursor or edit.end > source.len) return error.OverlappingRepairs;
        try output.appendSlice(allocator, source[cursor..edit.start]);
        try output.appendSlice(allocator, edit.replacement);
        cursor = edit.end;
    }
    try output.appendSlice(allocator, source[cursor..]);
    return output.toOwnedSlice(allocator);
}

fn readNormalizationDependency(
    allocator: std.mem.Allocator,
    path: []const u8,
    reader: ?precompile_imports.ImportReader,
) ![]u8 {
    if (reader) |custom| return custom.read(custom.context, allocator, path);
    return zts.file_io.readFile(allocator, path, 10 * 1024 * 1024);
}

fn dependenciesAreNormalized(
    allocator: std.mem.Allocator,
    authority: MigrationParseAuthority,
    path: []const u8,
    reader: ?precompile_imports.ImportReader,
    depth: u8,
) !bool {
    if (depth >= precompile_imports.max_import_depth) return false;
    var specifiers: std.ArrayListUnmanaged([]const u8) = .empty;
    defer specifiers.deinit(allocator);
    for (0..authority.ir_view.nodeCount()) |index| {
        const node: zts.parser.NodeIndex = @intCast(index);
        if (authority.ir_view.getTag(node) != .import_decl) continue;
        const declaration = authority.ir_view.getImportDecl(node) orelse continue;
        try specifiers.append(allocator, authority.ir_view.getString(declaration.module_idx) orelse continue);
    }
    for (authority.type_store.type_only_modules.items) |module| {
        if (module.kind != .import_type) continue;
        try specifiers.append(allocator, authority.type_store.typeOnlySpecifier(module) orelse continue);
    }
    for (specifiers.items) |specifier| {
        if (!std.mem.startsWith(u8, specifier, "./") and !std.mem.startsWith(u8, specifier, "../")) continue;
        const base = std.fs.path.dirname(path) orelse ".";
        const resolved = try precompile_imports.resolveCheckImportPath(allocator, base, specifier);
        defer allocator.free(resolved);
        const dependency = readNormalizationDependency(allocator, resolved, reader) catch return false;
        defer allocator.free(dependency);
        var owner: zts.DirectCheckSource = undefined;
        owner.initCompileInPlace(allocator, allocator, dependency, resolved) catch return false;
        defer owner.deinit();
        const records = owner.legacyRepairRecords();
        for (records.declarations) |declaration| {
            const keyword = declaration.keyword_span.text(dependency);
            if (std.mem.eql(u8, keyword, "structural") or std.mem.eql(u8, keyword, "nominal")) return false;
        }
        if (records.asserts.len > 0 or records.matches.len > 0) return false;
        if (owner.acceptedCapabilities() == null) return false;
        const nested = MigrationParseAuthority{
            .ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
            .atoms = &owner.atoms,
            .scopes = &owner.parser.scopes,
            .type_store = &owner.parser.type_store,
        };
        if (!try dependenciesAreNormalized(allocator, nested, resolved, reader, depth + 1)) return false;
    }
    return true;
}

pub fn migrateLegacyBatch(
    allocator: std.mem.Allocator,
    source: []const u8,
    context: CheckContext,
) !LegacyMigrationOutcome {
    var owner: zts.DirectCheckSource = undefined;
    try owner.initCompileInPlace(allocator, allocator, source, context.virtual_path);
    defer owner.deinit();
    const records = owner.legacyRepairRecords();
    const original_authority = MigrationParseAuthority{
        .ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
        .atoms = &owner.atoms,
        .scopes = &owner.parser.scopes,
        .type_store = &owner.parser.type_store,
    };

    var edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (edits.items) |edit| allocator.free(edit.replacement);
        edits.deinit(allocator);
    }
    var intents: std.ArrayListUnmanaged(RepairIntent) = .empty;
    var intents_owned = true;
    defer if (intents_owned) intents.deinit(allocator);
    var need_nominal_type = false;
    const need_match = records.matches.len > 0;
    const need_assert = records.asserts.len > 0;

    const nominal_type_alias = resolvedCoreAlias(original_authority, "Nominal", true) orelse "Nominal";
    const match_alias = resolvedCoreAlias(original_authority, "match", false) orelse "match";
    const assert_alias = resolvedCoreAlias(original_authority, "assert", false) orelse "assert";
    var descriptor: PatternDescriptor = .{ .alias = resolvedCoreAlias(original_authority, "P", false) orelse "P" };
    var next_callback_suffix: usize = 1;

    for (records.declarations) |declaration| {
        switch (declaration.kind) {
            .structural => {
                if (!std.mem.eql(u8, declaration.keyword_span.text(source), "structural")) continue;
                const replacement = try allocator.dupe(u8, "type");
                errdefer allocator.free(replacement);
                try edits.append(allocator, .{
                    .start = declaration.keyword_span.start,
                    .end = declaration.keyword_span.end,
                    .replacement = replacement,
                    .intent = .replace_legacy_declaration,
                });
                try intents.append(allocator, .replace_legacy_declaration);
            },
            .nominal => {
                if (!std.mem.eql(u8, declaration.keyword_span.text(source), "nominal")) continue;
                const body = switch (declaration.body) {
                    .present => |present| present.raw_span.text(source),
                    .absent => return error.UnsupportedRefactor,
                };
                const name = declaration.name_span.text(source);
                if (name.len == 0 or !isIdentStart(name[0])) return error.UnsupportedRefactor;
                const first = std.ascii.toLower(name[0]);
                const brand = try allocator.print("{c}{s}Brand", .{ first, name[1..] });
                defer allocator.free(brand);
                if (hasModuleParsedBinding(original_authority, brand)) return .refused;
                const export_prefix: []const u8 = if (declaration.export_span != null) "export " else "";
                const replacement = try allocator.print(
                    "declare const {s}: unique symbol;\n{s}type {s} = {s}<{s}, typeof {s}>;",
                    .{ brand, export_prefix, name, nominal_type_alias, body, brand },
                );
                errdefer allocator.free(replacement);
                try edits.append(allocator, .{
                    .start = declaration.full_span.start,
                    .end = declaration.full_span.end,
                    .replacement = replacement,
                    .intent = .replace_legacy_declaration,
                });
                try intents.append(allocator, .replace_legacy_declaration);
                need_nominal_type = true;
            },
        }
    }

    for (records.asserts) |record| {
        const replacement = try allocator.print("{s}({s});", .{
            assert_alias,
            record.predicate_span.text(source),
        });
        errdefer allocator.free(replacement);
        try edits.append(allocator, .{
            .start = record.full_span.start,
            .end = record.full_span.end,
            .replacement = replacement,
            .intent = .replace_legacy_assert,
        });
        try intents.append(allocator, .replace_legacy_assert);
    }

    for (records.matches, 0..) |record, record_index| {
        var nested = false;
        for (records.matches, 0..) |other, other_index| {
            if (record_index == other_index) continue;
            if (other.full_span.start <= record.full_span.start and
                record.full_span.end <= other.full_span.end)
            {
                nested = true;
                break;
            }
        }
        if (nested) continue;
        const replacement = try appendLegacyMatchReplacement(
            allocator,
            source,
            records.match_arms,
            record,
            match_alias,
            &descriptor,
            original_authority,
            &next_callback_suffix,
        );
        errdefer allocator.free(replacement);
        try edits.append(allocator, .{
            .start = record.full_span.start,
            .end = record.full_span.end,
            .replacement = replacement,
            .intent = .replace_legacy_match,
        });
        try intents.append(allocator, .replace_legacy_match);
    }

    if (edits.items.len == 0 and records.nominal_initializers.len == 0) {
        return .{ .no_forms = null };
    }
    if (edits.items.len > 0) {
        if (!try dependenciesAreNormalized(allocator, original_authority, context.virtual_path, context.import_reader, 0)) return .refused;
    }

    var prefix: std.ArrayListUnmanaged(u8) = .empty;
    defer prefix.deinit(allocator);
    if (need_nominal_type and resolvedCoreAlias(original_authority, "Nominal", true) == null) {
        if (hasModuleParsedBinding(original_authority, "Nominal")) return .refused;
        try prefix.appendSlice(allocator, "import type { Nominal } from \"zttp:core\";\n");
    }
    if (need_match or need_assert or descriptor.used) {
        var missing: std.ArrayListUnmanaged(u8) = .empty;
        defer missing.deinit(allocator);
        if (need_match and resolvedCoreAlias(original_authority, "match", false) == null) {
            if (hasModuleParsedBinding(original_authority, "match")) return .refused;
            try missing.appendSlice(allocator, "match");
        }
        if (need_assert and resolvedCoreAlias(original_authority, "assert", false) == null) {
            if (hasModuleParsedBinding(original_authority, "assert")) return .refused;
            if (missing.items.len > 0) try missing.appendSlice(allocator, ", ");
            try missing.appendSlice(allocator, "assert");
        }
        if (descriptor.used and resolvedCoreAlias(original_authority, "P", false) == null) {
            if (hasModuleParsedBinding(original_authority, "P")) return .refused;
            if (missing.items.len > 0) try missing.appendSlice(allocator, ", ");
            try missing.appendSlice(allocator, "P");
        }
        if (missing.items.len > 0) {
            try prefix.print(allocator, "import {{ {s} }} from \"zttp:core\";\n", .{missing.items});
        }
    }

    var migrated_buf: ?[]u8 = if (edits.items.len == 0)
        null
    else
        try applyLegacyBatchEdits(allocator, source, edits.items, prefix.items);
    defer if (migrated_buf) |buf| allocator.free(buf);
    const typed_source: []const u8 = migrated_buf orelse source;

    var typed_capture = TypedMigrationCapture{ .allocator = allocator, .source = typed_source };
    defer typed_capture.deinit();
    var migrated_check = try context.run(allocator, typed_source, typed_capture.observer());
    var migrated_check_owned = true;
    defer if (migrated_check_owned) migrated_check.deinit(allocator);
    if (migrated_check.analyzer_error) |err| return err;

    if (edits.items.len == 0 and typed_capture.evidence.items.len == 0) {
        migrated_check_owned = false;
        return .{ .no_forms = migrated_check };
    }
    if (edits.items.len == 0) {
        if (!try dependenciesAreNormalized(allocator, original_authority, context.virtual_path, context.import_reader, 0)) return .refused;
    }

    var nominal_edits: std.ArrayListUnmanaged(LegacyBatchEdit) = .empty;
    defer {
        for (nominal_edits.items) |edit| allocator.free(edit.replacement);
        nominal_edits.deinit(allocator);
    }
    const resolved_nominal_alias = resolvedCoreAlias(original_authority, "nominal", false);
    const nominal_alias = resolved_nominal_alias orelse "nominal";
    if (typed_capture.evidence.items.len > 0 and resolved_nominal_alias == null and
        hasModuleParsedBinding(original_authority, "nominal")) return .refused;
    for (typed_capture.evidence.items) |evidence| {
        const initializer = evidence.initializer_span.text(typed_source);
        if (initializer.len == 0) return .refused;
        const authored_target = evidence.annotation_span.text(typed_source);
        if (authored_target.len == 0) return .refused;
        const replacement = try allocator.print("{s}<{s}>({s})", .{ nominal_alias, authored_target, initializer });
        errdefer allocator.free(replacement);
        const edit = LegacyBatchEdit{
            .start = evidence.initializer_span.start,
            .end = evidence.initializer_span.end,
            .replacement = replacement,
            .intent = .wrap_implicit_nominal_initializer,
        };
        try nominal_edits.append(allocator, edit);
        try intents.append(allocator, .wrap_implicit_nominal_initializer);
    }
    if (intents.items.len == 0) {
        return .{ .no_forms = null };
    }
    var wrapped: ?[]u8 = null;
    defer if (wrapped) |value| allocator.free(value);
    if (nominal_edits.items.len > 0) {
        const nominal_prefix: []const u8 = if (resolved_nominal_alias == null)
            "import { nominal } from \"zttp:core\";\n"
        else
            "";
        wrapped = try applyLegacyBatchEdits(allocator, typed_source, nominal_edits.items, nominal_prefix);
    }
    const candidate = wrapped orelse migrated_buf orelse unreachable;

    var validation_capture = MigrationValidationCapture{
        .allocator = allocator,
        .original_source = source,
        .original_ir_view = original_authority.ir_view,
        .original_atoms = original_authority.atoms,
        .original_scopes = original_authority.scopes,
        .original_store = original_authority.type_store,
        .declarations = records.declarations,
        .asserts = records.asserts,
        .matches = records.matches,
        .match_arms = records.match_arms,
        .typed_source = typed_source,
        .typed_diagnostics = typed_capture.evidence.items,
        .candidate_source = candidate,
        .intents = intents.items,
    };
    var candidate_check = try context.run(allocator, candidate, validation_capture.observer());
    var candidate_check_owned = true;
    defer if (candidate_check_owned) candidate_check.deinit(allocator);
    if (candidate_check.analyzer_error) |err| return err;
    const hard_errors = candidate_check.parse_errors + candidate_check.link_errors +
        candidate_check.type_errors + candidate_check.bool_errors;
    if (hard_errors > 0 or !validation_capture.observed or !validation_capture.validated) {
        return .refused;
    }
    candidate_check_owned = false;
    intents_owned = false;
    if (wrapped) |value| {
        wrapped = null;
        return .{ .migrated = .{ .source = value, .intents = intents, .check = candidate_check } };
    }
    const owned_migrated = migrated_buf.?;
    migrated_buf = null;
    return .{ .migrated = .{ .source = owned_migrated, .intents = intents, .check = candidate_check } };
}

fn validateMigrationCandidateForTest(
    allocator: std.mem.Allocator,
    original: []const u8,
    context_original: []const u8,
    typed_source: []const u8,
    candidate: []const u8,
    intents: []const RepairIntent,
) !bool {
    var owner: zts.DirectCheckSource = undefined;
    try owner.initCompileInPlace(allocator, allocator, original, "handler.ts");
    defer owner.deinit();
    const records = owner.legacyRepairRecords();
    var capture = MigrationValidationCapture{
        .allocator = allocator,
        .original_source = context_original,
        .original_ir_view = zts.IrView.fromIRStore(&owner.parser.nodes, &owner.parser.constants),
        .original_atoms = &owner.atoms,
        .original_scopes = &owner.parser.scopes,
        .original_store = &owner.parser.type_store,
        .declarations = records.declarations,
        .asserts = records.asserts,
        .matches = records.matches,
        .match_arms = records.match_arms,
        .typed_source = typed_source,
        .typed_diagnostics = &.{},
        .candidate_source = candidate,
        .intents = intents,
    };
    var check = try precompile.runCheckOnlyFromSourceWithOptions(allocator, candidate, "handler.ts", .{
        .json_mode = true,
        .analysis_observer = capture.observer(),
    });
    defer check.deinit(allocator);
    if (check.analyzer_error) |err| return err;
    return capture.observed and capture.validated;
}

test "M4 accepts an exact mixed batch and refuses unrelated candidate bytes" {
    const original =
        "structural Command = { kind: string };\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert command.kind !== \"\";\n" ++
        "  return match (command) { when { kind: \"echo\" }: \"yes\", default: \"no\" };\n" ++
        "}\n";
    const exact =
        "import { match, assert } from \"zttp:core\";\n" ++
        "type Command = { kind: string };\n" ++
        "function choose(command: Command): string {\n" ++
        "  assert(command.kind !== \"\");\n" ++
        "  return match(command).with({ kind: \"echo\" }, () => \"yes\").otherwise(() => \"no\");\n" ++
        "}\n";
    const intents = [_]RepairIntent{ .replace_legacy_declaration, .replace_legacy_assert, .replace_legacy_match };
    try std.testing.expect(try validateMigrationCandidateForTest(std.testing.allocator, original, original, exact, exact, &intents));
    const tampered = exact ++ "const unrelated = 1;\n";
    try std.testing.expect(!try validateMigrationCandidateForTest(std.testing.allocator, original, original, exact, tampered, &intents));
    const wrong_original = original ++ "\n";
    try std.testing.expect(!try validateMigrationCandidateForTest(std.testing.allocator, original, wrong_original, exact, exact, &intents));
}
