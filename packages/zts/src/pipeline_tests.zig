//! Tests for the analysis pipeline: resolution, checked passes, contract extraction, and module analysis sessions.

const std = @import("std");
const parser_mod = @import("zts-engine").parser;
const bool_checker_mod = @import("bool_checker.zig");
const type_checker_mod = @import("type_checker.zig");
const strict_checker_mod = @import("strict_checker.zig");
const handler_verifier_mod = @import("handler_verifier.zig");
const handler_function_mod = @import("handler_function.zig");
const path_generator_mod = @import("path_generator.zig");
const property_diagnostics_mod = @import("property_diagnostics.zig");
const flow_checker_mod = @import("flow_checker.zig");
const context_mod = @import("zts-engine").context;
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");
const modules_mod = @import("zts-engine").modules;
const module_types_mod = @import("module_types.zig");
const abi_types_mod = @import("abi_types.zig");
const ir_mod = @import("zts-engine").parser.ir;
const handler_contract_mod = @import("zts-contracts").handler_contract;
const contract_builder_mod = @import("contract_builder.zig");
const manifest_registry_mod = @import("manifest_registry.zig");
const bytecode_mod = @import("zts-engine").bytecode;
const handler_analyzer_mod = @import("zts-engine").handler_analyzer;
const source_frontend_mod = @import("zts-engine").source_frontend;
const string_mod = @import("zts-engine").string;
const effect_inference = @import("effect_inference.zig");
const diagnostic_catalog_mod = @import("diagnostic_catalog.zig");
const diagnostic_projection_mod = @import("diagnostic_projection.zig");
const function_specs_mod = @import("function_specs.zig");
const import_signatures_mod = @import("import_signatures.zig");
const proof_trace_mod = @import("proof_trace.zig");
const NodeIndex = ir_mod.NodeIndex;
const IrView = ir_mod.IrView;
const AtomTable = context_mod.AtomTable;
const TypeEnv = type_env_mod.TypeEnv;
const TypePool = type_pool_mod.TypePool;
const TypeSyntax = parser_mod.type_syntax;
const HandlerContract = handler_contract_mod.HandlerContract;
const VerificationInfo = handler_contract_mod.VerificationInfo;
const ContractBuilder = contract_builder_mod.ContractBuilder;
const PatternDispatchTable = bytecode_mod.PatternDispatchTable;
const PatternType = bytecode_mod.PatternType;
const pipeline_mod = @import("pipeline.zig");
const ExtractContractOptions = pipeline_mod.ExtractContractOptions;
const ContractExtraction = pipeline_mod.ContractExtraction;
const ModuleAnalysisSession = pipeline_mod.ModuleAnalysisSession;
const ParsedModule = pipeline_mod.ParsedModule;
const extractContract = pipeline_mod.extractContract;
const resolve = pipeline_mod.resolve;
const TypeEnvStorage = pipeline_mod.TypeEnvStorage;
const ModuleFacts = pipeline_mod.ModuleFacts;
const ImportedEffect = pipeline_mod.ImportedEffect;
const ExportEffect = pipeline_mod.ExportEffect;
const buildModuleFacts = pipeline_mod.buildModuleFacts;
const CheckedModule = pipeline_mod.CheckedModule;
const LoadedModuleEffects = pipeline_mod.LoadedModuleEffects;
const importedEffectsForLoadedModule = pipeline_mod.importedEffectsForLoadedModule;
const ResolvedModule = pipeline_mod.ResolvedModule;
const ModuleSourceTypeInput = pipeline_mod.ModuleSourceTypeInput;
const EffectFacts = pipeline_mod.EffectFacts;
const projectFlowProperties = pipeline_mod.projectFlowProperties;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

pub const JsParser = parser_mod.JsParser;

fn parseSourceForTest(allocator: std.mem.Allocator, source: []const u8) !struct {
    js_parser: JsParser,
    root: NodeIndex,
} {
    var js_parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    errdefer js_parser.deinit();
    const root = try js_parser.parse();
    return .{ .js_parser = js_parser, .root = root };
}

fn readGraphBaselineFile(allocator: std.mem.Allocator, path: []const u8) modules_mod.module_graph.ReadFileError![]const u8 {
    const source: []const u8 = if (std.mem.endsWith(u8, path, "shared.ts"))
        \\import { sqlOne } from "zttp:sql";
        \\export function shared() {
        \\  return fetchSync("https://shared.example/a");
        \\}
    else if (std.mem.endsWith(u8, path, "left.ts"))
        \\import { shared } from "./shared.ts";
        \\import { env } from "zttp:env";
        \\export function left() {
        \\  shared();
        \\  env("LEFT_TOKEN");
        \\  return fetchSync("https://left.example/a");
        \\}
    else if (std.mem.endsWith(u8, path, "right.ts"))
        \\import { shared } from "./shared.ts";
        \\import { cacheGet } from "zttp:cache";
        \\export function right() {
        \\  shared();
        \\  cacheGet("RIGHT_CACHE", "key");
        \\  return fetchSync("https://right.example/a");
        \\}
    else if (std.mem.endsWith(u8, path, "typed-bad.ts"))
        \\export function request() {
        \\  const port: number = "bad";
        \\  return fetchSync("https://typed-dependency.example/a");
        \\}
    else
        return error.FileNotFound;

    return allocator.dupe(u8, source);
}

fn readSiblingEffectFile(allocator: std.mem.Allocator, path: []const u8) modules_mod.module_graph.ReadFileError![]const u8 {
    if (!std.mem.endsWith(u8, path, "dep.ts")) return error.FileNotFound;
    return allocator.dupe(u8,
        \\import { cacheSet } from "zttp:cache";
        \\export function mutate() { cacheSet("state", "key", "value"); }
    );
}

const GraphCallbackModule = enum {
    shared,
    left,
    right,
    entry,
};

const GraphCallbackProbe = struct {
    modules: [4]GraphCallbackModule = undefined,
    count: usize = 0,
    fail_after: ?usize = null,
};

threadlocal var active_graph_callback_probe: ?*GraphCallbackProbe = null;

fn graphCallbackModule(view: IrView) ?GraphCallbackModule {
    for (0..view.nodeCount()) |idx| {
        const node: NodeIndex = @intCast(idx);
        const tag = view.getTag(node) orelse continue;
        if (tag != .import_decl) continue;
        const import_decl = view.getImportDecl(node) orelse continue;
        const module_name = view.getString(import_decl.module_idx) orelse continue;
        if (std.mem.eql(u8, module_name, "zttp:sql")) return .shared;
        if (std.mem.eql(u8, module_name, "zttp:env")) return .left;
        if (std.mem.eql(u8, module_name, "zttp:cache")) return .right;
        if (std.mem.eql(u8, module_name, "zttp:fetch")) return .entry;
    }
    return null;
}

fn recordGraphModuleScan(view: IrView) anyerror!void {
    const probe = active_graph_callback_probe orelse return error.GraphCallbackProbeMissing;
    if (probe.count >= probe.modules.len) return error.GraphCallbackCountExceeded;
    probe.modules[probe.count] = graphCallbackModule(view) orelse
        return error.GraphCallbackModuleUnknown;
    probe.count += 1;
    if (probe.fail_after == probe.count) return error.GraphCallbackRefused;
}

fn serializeContractForTest(allocator: std.mem.Allocator, contract: *const HandlerContract) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try handler_contract_mod.writeContractJson(contract, &output.writer);
    return output.toOwnedSlice();
}

fn expectSerializedContractFragment(contract: *const HandlerContract, expected: []const u8) !void {
    const json = try serializeContractForTest(testing.allocator, contract);
    defer testing.allocator.free(json);
    try testing.expect(std.mem.find(u8, json, expected) != null);
}

fn extractSessionContractForTest(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    opts: ExtractContractOptions,
) !ContractExtraction {
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromExisting(view, root, &atoms),
        .{ .extraction = opts },
    );
    defer analysis.deinit();
    try analysis.complete();

    var contract = try analysis.extractContract(filename);
    errdefer contract.deinit(allocator);
    return .{
        .contract = contract,
        .export_effects = analysis.takeExportEffects(),
    };
}

fn expectStringSlices(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_item, actual_item| {
        try testing.expectEqualStrings(expected_item, actual_item);
    }
}

test "ParsedModule.fromExisting wraps an IR view" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const x = true;\n");
    defer parsed_state.js_parser.deinit();

    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    try testing.expect(view.isValid(parsed.root));
}

test "pipeline.resolve does not emit a module after analysis allocation failure" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const enabled = true;\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, resolve(failing.allocator(), parsed, .{ .type_env = null, .strict = false }));
}

test "TypeEnvStorage rejects a poisoned TypePool" {
    const allocator = testing.allocator;
    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });

    try testing.expectError(error.OutOfMemory, storage.initWithSource(failing.allocator(), .omitted));
    try testing.expect(storage.envPtr() == null);
    try storage.initWithSource(allocator, .omitted);
    try testing.expect(storage.envPtr() != null);
}

test "TypeEnvStorage rejects a late poisoned TypePool" {
    const allocator = testing.allocator;
    var storage: TypeEnvStorage = .{};
    storage.pool = TypePool.init(allocator);
    defer storage.pool.deinit(allocator);
    try storage.pool.ensureHealthy();
    storage.env = TypeEnv.init(allocator, &storage.pool);
    defer storage.env.deinit();
    try storage.pool.ensureHealthy();
    module_types_mod.populateModuleTypes(&storage.env, &storage.pool, allocator);
    abi_types_mod.populateHandlerAbiTypes(&storage.env, &storage.pool, allocator);
    try storage.pool.ensureHealthy();
    try storage.env.populateSourceTypes(.omitted);
    try storage.pool.ensureHealthy();

    const record = storage.pool.addRecord(allocator, &.{.{
        .name_start = 0,
        .name_len = 0,
        .type_idx = storage.pool.idx_string,
        .optional = false,
    }});
    try storage.pool.ensureHealthy();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    _ = storage.pool.makeReadonly(failing.allocator(), record);

    try testing.expectError(error.OutOfMemory, storage.finishInitialization());
    try testing.expect(storage.envPtr() == null);
}

test "TypeEnvStorage initializes module types with omitted source types" {
    const allocator = testing.allocator;
    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);

    try storage.initWithSource(allocator, .omitted);
    try testing.expect(storage.envPtr() != null);
}

test "TypeEnvStorage rejects a second initialization before allocation" {
    const allocator = testing.allocator;
    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);

    try storage.initWithSource(allocator, .omitted);
    const original_env = storage.envPtr().?;
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });

    try testing.expectError(
        error.TypeEnvironmentAlreadyInitialized,
        storage.initWithSource(failing.allocator(), .omitted),
    );
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(original_env, storage.envPtr().?);
    try storage.pool.ensureHealthy();

    storage.deinit(allocator);
    try testing.expect(storage.envPtr() == null);
    try storage.initWithSource(allocator, .omitted);
    try testing.expect(storage.envPtr() != null);
    try storage.pool.ensureHealthy();
}

fn rejectingModuleScan(_: IrView) anyerror!void {
    return error.TestModuleScanRan;
}

test "ModuleAnalysisSession requires completion and permits one extraction" {
    const allocator = testing.allocator;
    const source = "function handler(req) { return Response.text('ok'); }\n";
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(allocator, parsed, .{});
    defer analysis.deinit();

    try testing.expectError(error.AnalysisNotCompleted, analysis.facts());
    try testing.expectError(error.AnalysisNotCompleted, analysis.pathEffectFacts());
    try testing.expectError(error.AnalysisNotCompleted, analysis.setImportedEffects(&.{}));
    try testing.expectError(error.AnalysisNotCompleted, analysis.extractContract("owner.ts"));
    try analysis.complete();
    try testing.expectError(error.AnalysisAlreadyAttempted, analysis.complete());
    _ = try analysis.facts();
    const first_path_effects = try analysis.pathEffectFacts();
    const second_path_effects = try analysis.pathEffectFacts();
    switch (first_path_effects) {
        .complete => |first| switch (second_path_effects) {
            .complete => |second| try testing.expect(first == second),
            .unavailable => return error.EffectFactsExpected,
        },
        .unavailable => return error.EffectFactsExpected,
    }
    try analysis.setImportedEffects(&.{});

    var contract = try analysis.extractContract("owner.ts");
    defer contract.deinit(allocator);
    try testing.expectEqualStrings("owner.ts", contract.handler.path);
    try testing.expectError(
        error.ContractExtractionAlreadyAttempted,
        analysis.extractContract("owner.ts"),
    );
}

test "partial contract facts do not suppress imported export type diagnostics" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator,
        \\import { sha256 as digest } from "zttp:crypto";
        \\const digested = digest("a", "b");
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var storage: TypeEnvStorage = .{};
    try storage.initWithSource(allocator, .omitted);
    defer storage.deinit(allocator);
    var partial = ModuleFacts{ .allocator = allocator };
    defer partial.deinit();
    var resolved = try resolve(allocator, parsed, .{
        .type_env = storage.envPtr(),
        .strict = false,
        .module_facts = &partial,
    });
    defer resolved.deinit();
    try testing.expectEqual(@as(u32, 1), resolved.typeErrorCount());
    const diagnostic = resolved.type_checker.?.getDiagnostics()[0];
    try testing.expectEqual(type_checker_mod.DiagnosticKind.arg_count_mismatch, diagnostic.kind);
    try testing.expect(std.mem.find(u8, diagnostic.message, "expected 1, got 2") != null);
}

test "ModuleAnalysisSession caches unavailable path effects after one attempt" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(failing.allocator(), parsed, .{});
    defer analysis.deinit();
    try analysis.complete();
    const changed = [_]ImportedEffect{.{ .slot = 0, .effect = .{ .callable = .{ .writes = true } } }};

    failing.fail_index = failing.alloc_index;
    switch (try analysis.pathEffectFacts()) {
        .unavailable => {},
        .complete => return error.UnavailableEffectFactsExpected,
    }
    try testing.expect(failing.has_induced_failure);

    failing.fail_index = std.math.maxInt(usize);
    try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&changed));
    try testing.expectError(error.ImportedEffectsFrozen, analysis.setContractContext(.{ .imported_effects = &changed }));
    try analysis.setContractContext(.{ .verification = .{ .exhaustive_returns = true, .results_safe = true, .unreachable_code = true } });
    switch (try analysis.pathEffectFacts()) {
        .unavailable => {},
        .complete => return error.UnavailableEffectFactsExpected,
    }
}

test "ModuleAnalysisSession freezes imported summaries for paths and contracts" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\import { run } from "./helper.ts";
        \\function handler(req) { run(); return Response.text("ok"); }
    , .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromExisting(view, root, &atoms);

    for ([_]ModuleAnalysisSession.Profile{ .contract_only, .sound_extraction, .full }) |profile| {
        for ([_]bool{ false, true }) |writes| {
            var analysis: ModuleAnalysisSession = .{};
            switch (profile) {
                .contract_only => try analysis.initContractOnly(allocator, parsed, .{}),
                .sound_extraction => try analysis.initSoundExtraction(allocator, parsed, .{ .strict = false }),
                .full => try analysis.initFull(allocator, parsed, .{ .strict = false }),
            }
            defer analysis.deinit();
            try analysis.complete();
            const facts_ptr = try analysis.facts();
            try testing.expectEqual(@as(usize, 1), facts_ptr.imports.items.len);
            const slot = facts_ptr.imports.items[0].slot;
            const selected = [_]ImportedEffect{.{ .slot = slot, .effect = .{ .callable = .{ .writes = writes } } }};
            const changed = [_]ImportedEffect{.{ .slot = slot, .effect = .{ .callable = .{ .writes = !writes } } }};

            // Completion still permits dependency assembly. Both setters can
            // replace a genuinely different summary before facts are requested.
            try analysis.setImportedEffects(&changed);
            try analysis.setContractContext(.{ .imported_effects = &selected });
            try analysis.setImportedEffects(&changed);
            try analysis.setImportedEffects(&selected);
            const path_effects = switch (try analysis.pathEffectFacts()) {
                .complete => |effects| effects,
                .unavailable => return error.EffectFactsExpected,
            };
            const path_row = path_effects.lookup("handler") orelse return error.FunctionNotFound;
            try testing.expectEqual(writes, path_row.writes);
            try testing.expect(!path_row.lower_bound);

            try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&changed));
            try testing.expectError(error.ImportedEffectsFrozen, analysis.setContractContext(.{
                .imported_effects = &changed,
            }));

            // Equal values in separate storage do not change dependencies.
            // Verification and dispatch metadata may arrive after path facts.
            const equivalent = selected;
            const verification = VerificationInfo{
                .exhaustive_returns = true,
                .results_safe = true,
                .unreachable_code = true,
            };
            var dispatch = PatternDispatchTable.init(allocator);
            defer dispatch.deinit();
            try analysis.setImportedEffects(&equivalent);
            try analysis.setContractContext(.{
                .imported_effects = &equivalent,
                .dispatch = &dispatch,
                .verification = verification,
            });
            var contract = try analysis.extractContract("frozen.ts");
            defer contract.deinit(allocator);
            const properties = contract.properties orelse return error.PropertiesMissing;
            try testing.expectEqual(!writes, properties.read_only);
            try testing.expectEqual(verification, contract.verification.?);
            const cached = switch (try analysis.pathEffectFacts()) {
                .complete => |effects| effects,
                .unavailable => return error.EffectFactsExpected,
            };
            try testing.expect(path_effects == cached);
            try testing.expectEqual(writes, cached.lookup("handler").?.writes);
        }
    }
}

test "ModuleAnalysisSession frozen imported effects retain slots and result kinds" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "function handler(req) { return Response.text('ok'); }");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    const outcomes = [_]ExportEffect{ .{ .callable = .{} }, .{ .data = .{} }, .blocked };
    for (outcomes, 0..) |outcome, index| {
        var analysis: ModuleAnalysisSession = .{};
        try analysis.initContractOnly(allocator, parsed, .{});
        defer analysis.deinit();
        try analysis.complete();
        const selected = [_]ImportedEffect{.{ .slot = 0, .effect = outcome }};
        try analysis.setImportedEffects(&selected);
        _ = try analysis.pathEffectFacts();
        const equivalent = selected;
        try analysis.setImportedEffects(&equivalent);
        try analysis.setContractContext(.{ .imported_effects = &equivalent });
        for (outcomes, 0..) |other, other_index| {
            if (index == other_index) continue;
            const changed = [_]ImportedEffect{.{ .slot = 0, .effect = other }};
            try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&changed));
        }
        const changed_slot = [_]ImportedEffect{.{ .slot = 1, .effect = outcome }};
        try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&changed_slot));
        try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&.{}));
    }
}

test "ModuleAnalysisSession does not retry a refused sound analysis" {
    const allocator = testing.allocator;
    const source =
        \\function handler(req) { if ({}) { const unreachable = true; } return Response.text("ok"); }
    ;
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initSoundExtraction(allocator, parsed, .{ .strict = false });
    defer analysis.deinit();

    try testing.expectError(error.SoundModeViolation, analysis.complete());
    try testing.expectError(error.AnalysisAlreadyAttempted, analysis.complete());
    try testing.expectError(error.AnalysisNotCompleted, analysis.extractContract("refused.ts"));
}

test "ModuleAnalysisSession cleans a partial completion failure" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(failing.allocator(), parsed, .{ .extraction = .{
        .capture_export_effects = true,
    } });
    defer analysis.deinit();

    try testing.expectError(error.OutOfMemory, analysis.complete());
    try testing.expect(failing.has_induced_failure);
    try testing.expectError(error.AnalysisAlreadyAttempted, analysis.complete());
}

test "ModuleAnalysisSession publishes owned exports for both extraction profiles" {
    const allocator = testing.allocator;
    const source =
        \\export function sibling() { return Date.now(); }
        \\function handler(req) { return Response.text("ok"); }
    ;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromExisting(view, root, &atoms);

    inline for (.{ ModuleAnalysisSession.Profile.contract_only, .sound_extraction }) |profile| {
        var analysis: ModuleAnalysisSession = .{};
        const extraction_opts = ExtractContractOptions{
            .strict = false,
            .capture_export_effects = true,
        };
        if (profile == .contract_only) {
            try analysis.initContractOnly(allocator, parsed, .{ .extraction = extraction_opts });
        } else {
            try analysis.initSoundExtraction(allocator, parsed, extraction_opts);
        }
        try analysis.complete();

        var contract = try analysis.extractContract("exports.ts");
        const contract_json = try serializeContractForTest(allocator, &contract);
        defer allocator.free(contract_json);
        try testing.expect(std.mem.find(u8, contract_json, "effectAnalysisComplete") == null);
        try testing.expect(std.mem.find(u8, contract_json, "effect_analysis_complete") == null);
        contract.deinit(allocator);
        var effects = analysis.takeExportEffects() orelse return error.ExportEffectsMissing;
        analysis.deinit();
        defer effects.deinit(allocator);

        switch (effects.lookup("sibling")) {
            .callable => |row| try testing.expect(!row.deterministic),
            .data, .blocked => return error.CallableExportExpected,
        }
    }
}

test "ambient egress summary follows inline callbacks but not named callback values" {
    const allocator = testing.allocator;
    const named_source =
        \\export function leaky() {
        \\  return fetchSync("https://named.example/a");
        \\}
        \\function handler(req) {
        \\  [1].map(leaky);
        \\  return Response.text("ok");
        \\}
    ;
    const inline_source =
        \\function handler(req) {
        \\  [1].map(() => fetchSync("https://inline.example/a"));
        \\  return Response.text("ok");
        \\}
    ;
    var named = try extractSessionContractForTest(
        allocator,
        named_source,
        "named-callback.ts",
        .{ .strict = false, .capture_export_effects = true },
    );
    defer named.deinit(allocator);
    var inline_callback = try extractSessionContractForTest(
        allocator,
        inline_source,
        "inline-callback.ts",
        .{ .strict = false },
    );
    defer inline_callback.deinit(allocator);

    const named_props = named.contract.properties orelse return error.MissingProperties;
    const inline_props = inline_callback.contract.properties orelse return error.MissingProperties;
    try testing.expect(!named_props.has_egress);
    try testing.expect(inline_props.has_egress);

    const exports = named.export_effects orelse return error.ExportEffectsMissing;
    switch (exports.lookup("leaky")) {
        .callable => |row| {
            try testing.expect(row.pure);
            try testing.expect(!row.has_egress);
            try testing.expect(!row.writes);
            try testing.expect(row.lower_bound);
        },
        .data, .blocked => return error.CallableExportExpected,
    }

    try testing.expectEqual(@as(usize, 1), named.contract.function_effect_capsules.items.len);
    const capsule = named.contract.function_effect_capsules.items[0];
    try testing.expectEqualStrings("leaky", capsule.function);
    try testing.expectEqual(@as(usize, 0), capsule.declared.items.len);
    try testing.expectEqual(@as(usize, 0), capsule.inferred.items.len);
    try testing.expect(!capsule.discharged);
    try testing.expect(capsule.exported);
    try testing.expect(capsule.handler_reachable);
}

test "no-handler properties include every unused builtin import" {
    const allocator = testing.allocator;
    const cases = [_]struct {
        source: []const u8,
        read_only: bool,
        stateless: bool,
        retry_safe: bool,
    }{
        .{
            .source = "import { cacheGet } from \"zttp:cache\";",
            .read_only = true,
            .stateless = false,
            .retry_safe = true,
        },
        .{
            .source = "import { cacheSet } from \"zttp:cache\";",
            .read_only = false,
            .stateless = false,
            .retry_safe = false,
        },
    };

    for (cases) |case| {
        var extraction = try extractSessionContractForTest(
            allocator,
            case.source,
            "no-handler-builtin.ts",
            .{ .strict = false },
        );
        defer extraction.deinit(allocator);
        const contract = &extraction.contract;
        const props = contract.properties orelse return error.MissingProperties;
        try testing.expect(!props.pure);
        try testing.expectEqual(case.read_only, props.read_only);
        try testing.expectEqual(case.stateless, props.stateless);
        try testing.expectEqual(case.retry_safe, props.retry_safe);
        try testing.expect(!props.deterministic);
        try testing.expect(!props.has_egress);
        try testing.expect(!props.idempotent);
        try testing.expect(!contract.effect_analysis_complete);
    }
}

test "no-handler properties include an unused registered partner import" {
    const allocator = testing.allocator;
    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:legacy-summary",
        \\  "exports": [
        \\    { "name": "lookup", "effect": "read", "returns": "result" }
        \\  ]
        \\}
    ;
    var manifest = try @import("zts-engine").module_manifest.parse(allocator, manifest_json);
    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    registry.register(manifest) catch |err| {
        manifest.deinit(allocator);
        return err;
    };

    var extraction = try extractSessionContractForTest(
        allocator,
        "import { lookup } from \"zttp-ext:legacy-summary\";",
        "no-handler-partner.ts",
        .{ .strict = false, .manifest_registry = &registry },
    );
    defer extraction.deinit(allocator);

    const contract = &extraction.contract;
    const props = contract.properties orelse return error.MissingProperties;
    try testing.expect(!props.pure);
    try testing.expect(props.read_only);
    try testing.expect(props.stateless);
    try testing.expect(props.retry_safe);
    try testing.expect(!props.deterministic);
    try testing.expect(!props.has_egress);
    try testing.expect(!props.idempotent);
    try testing.expect(!contract.effect_analysis_complete);
}

test "late export capture failure releases a transferred rate limit namespace" {
    const allocator = testing.allocator;
    const source =
        \\import { rateCheck } from "zttp:ratelimit";
        \\export function allowed() { return rateCheck("login-attempts", 5, 60); }
        \\function handler(req) { return Response.text(String(allowed())); }
    ;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromExisting(view, root, &atoms);

    const Run = struct {
        fn extract(run_allocator: std.mem.Allocator, module: ParsedModule) !void {
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initContractOnly(run_allocator, module, .{ .extraction = .{
                .capture_export_effects = true,
            } });
            defer analysis.deinit();
            try analysis.complete();

            var contract = try analysis.extractContract("rate-limit.ts");
            defer contract.deinit(run_allocator);
            try testing.expect(contract.rate_limiting != null);
            var effects = analysis.takeExportEffects() orelse return error.ExportEffectsMissing;
            defer effects.deinit(run_allocator);
        }
    };

    // A run interns names into the shared atom table, and a later run finds
    // them there. Warm the table and disable resize and remap in both passes
    // so the failure index does not depend on in-place allocator growth.
    try Run.extract(allocator, parsed);

    var counting = std.testing.FailingAllocator.init(allocator, .{
        .resize_fail_index = 0,
    });
    try Run.extract(counting.allocator(), parsed);
    try testing.expect(counting.alloc_index > 0);

    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = counting.alloc_index - 1,
        .resize_fail_index = 0,
    });
    try testing.expectError(error.OutOfMemory, Run.extract(failing.allocator(), parsed));
    try testing.expect(failing.has_induced_failure);
}

test "ModuleAnalysisSession refuses extraction retry after allocation failure" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(failing.allocator(), parsed, .{ .extraction = .{
        .capture_export_effects = true,
    } });
    defer analysis.deinit();
    try analysis.complete();

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, analysis.extractContract("allocation.ts"));
    try testing.expect(failing.has_induced_failure);
    try testing.expect(analysis.contract_effect_facts == null);
    try testing.expect(analysis.takeExportEffects() == null);
    try testing.expectError(
        error.ContractExtractionAlreadyAttempted,
        analysis.extractContract("allocation.ts"),
    );
}

test "ModuleAnalysisSession profiles preserve type diagnostic acceptance" {
    const allocator = testing.allocator;
    const source =
        \\const joined = 1 + "y";
        \\function handler(req: Request): Response {
        \\  return Response.text(String(joined));
        \\}
    ;
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, "profile.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    const parsed = ParsedModule.fromTypedExisting(
        accepted.ir_view,
        accepted.root,
        accepted.atoms,
        accepted.type_store,
    );

    var contract_only: ModuleAnalysisSession = .{};
    try contract_only.initContractOnly(allocator, parsed, .{
        .extraction = .{ .source_types = .{ .direct = "profile.ts" } },
    });
    defer contract_only.deinit();
    try contract_only.complete();
    var contract = try contract_only.extractContract("profile.ts");
    defer contract.deinit(allocator);

    var sound: ModuleAnalysisSession = .{};
    try sound.initSoundExtraction(allocator, parsed, .{
        .strict = false,
        .source_types = .{ .direct = "profile.ts" },
    });
    defer sound.deinit();
    try testing.expectError(error.SoundModeViolation, sound.complete());
}

test "ModuleAnalysisSession full profile supports typed and untyped extraction" {
    const allocator = testing.allocator;
    const typed_source = "function handler(req: Request): Response { return Response.text('ok'); }\n";
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, typed_source, "typed.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    const typed_parsed = ParsedModule.fromTypedExisting(
        accepted.ir_view,
        accepted.root,
        accepted.atoms,
        accepted.type_store,
    );

    var typed: ModuleAnalysisSession = .{};
    try typed.initFull(allocator, typed_parsed, .{
        .source_types = .{ .direct = "typed.ts" },
        .strict = false,
    });
    defer typed.deinit();
    try testing.expect(!typed.type_env_storage.initialized);
    try testing.expect(typed.resolved == null);
    try typed.complete();
    try testing.expect((try typed.resolvedForReport()).type_checker != null);
    var typed_contract = try typed.extractContract("typed.ts");
    defer typed_contract.deinit(allocator);

    var untyped_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer untyped_state.js_parser.deinit();
    const untyped_view = IrView.fromIRStore(&untyped_state.js_parser.nodes, &untyped_state.js_parser.constants);
    const untyped_parsed = ParsedModule.fromExisting(untyped_view, untyped_state.root, null);
    var untyped: ModuleAnalysisSession = .{};
    try untyped.initFull(allocator, untyped_parsed, .{ .strict = false });
    defer untyped.deinit();
    try untyped.complete();
    try testing.expect((try untyped.resolvedForReport()).type_checker == null);
    try testing.expectEqual(ModuleAnalysisSession.PassState.ready, untyped.contract_type_state);
    var untyped_contract = try untyped.extractContract("untyped.ts");
    defer untyped_contract.deinit(allocator);
    try testing.expectEqual(ModuleAnalysisSession.PassState.completed, untyped.contract_type_state);
}

test "ModuleAnalysisSession keeps skipped passes distinct" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    const handler = handler_function_mod.findHandlerFunction(view, parsed.root) orelse
        return error.HandlerNotFound;

    var session: ModuleAnalysisSession = .{};
    try session.initFull(allocator, parsed, .{ .strict = false });
    defer session.deinit();
    try session.complete();
    try testing.expectEqual(ModuleAnalysisSession.PassState.skipped, session.verifier_state);
    try testing.expectEqual(ModuleAnalysisSession.PassState.skipped, session.flow_state);
    try testing.expectError(error.AnalysisPassUnavailable, session.runVerifier(handler));
    try testing.expectError(error.AnalysisPassUnavailable, session.runFlow(handler));
}

test "ModuleAnalysisSession refuses publication after failed selected passes" {
    const allocator = testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) { return Response.text('ok'); }
    ;
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    const handler = handler_function_mod.findHandlerFunction(view, parsed.root) orelse
        return error.HandlerNotFound;

    inline for (.{ true, false }) |select_verifier| {
        var failing = std.testing.FailingAllocator.init(allocator, .{
            .fail_index = std.math.maxInt(usize),
        });
        var session: ModuleAnalysisSession = .{};
        try session.initFull(failing.allocator(), parsed, .{
            .strict = false,
            .select_verifier = select_verifier,
            .select_flow = !select_verifier,
        });
        defer session.deinit();
        try session.complete();
        try session.prepareChecked(handler, .{ .module_facts = try session.facts() });

        failing.fail_index = failing.alloc_index;
        if (select_verifier) {
            try testing.expectError(error.OutOfMemory, session.runVerifier(handler));
            try testing.expectError(error.AnalysisPassUnavailable, session.runVerifier(handler));
        } else {
            try testing.expectError(error.OutOfMemory, session.runFlow(handler));
            try testing.expectError(error.AnalysisPassUnavailable, session.runFlow(handler));
        }
        try testing.expect(failing.has_induced_failure);
        failing.fail_index = std.math.maxInt(usize);
        try testing.expectError(error.AnalysisPassIncomplete, session.extractContract("failed-pass.ts"));
        try testing.expect(session.takeExportEffects() == null);
    }
}

test "ModuleAnalysisSession explicit refusal stops selected passes and extraction" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    const handler = handler_function_mod.findHandlerFunction(view, parsed.root) orelse
        return error.HandlerNotFound;

    var session: ModuleAnalysisSession = .{};
    try session.initFull(allocator, parsed, .{
        .strict = false,
        .select_verifier = true,
        .select_flow = true,
    });
    defer session.deinit();
    try session.complete();
    session.refuseResolution();
    _ = (try session.resolvedForReport()).boolDiagnostics();
    try testing.expectError(error.AnalysisPassUnavailable, session.runVerifier(handler));
    try testing.expectError(error.AnalysisPassUnavailable, session.runFlow(handler));
    try testing.expectError(error.AnalysisNotResolved, session.extractContract("refused.ts"));
}

test "ModuleAnalysisSession extraction runs the selected flow pass once" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(
        allocator,
        "function handler(req) { return Response.text('ok'); }\n",
    );
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    const handler = handler_function_mod.findHandlerFunction(view, parsed.root) orelse
        return error.HandlerNotFound;

    var session: ModuleAnalysisSession = .{};
    try session.initSoundExtraction(allocator, parsed, .{ .strict = false, .flow = true });
    defer session.deinit();
    try session.complete();
    var contract = try session.extractContract("flow-after.ts");
    defer contract.deinit(allocator);
    try testing.expectEqual(@as(u32, 0), session.flowErrorCount());
    _ = try session.completedFlow();
    try testing.expectError(error.AnalysisPassUnavailable, session.runFlow(handler));
}

fn extractOwnedSessionResultsForTest(allocator: std.mem.Allocator) !ContractExtraction {
    const source = "export function sibling() { return Date.now(); }\n" ++
        "function handler(req: Request): Response { return Response.text('ok'); }\n";
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initInPlace(allocator, allocator, source, "owned.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    const view = IrView.fromIRStore(&frontend.parser.nodes, &frontend.parser.constants);

    var session: ModuleAnalysisSession = .{};
    try session.initContractOnly(
        allocator,
        ParsedModule.fromTypedExisting(view, accepted.root, accepted.atoms, accepted.type_store),
        .{ .extraction = .{ .source_types = .{ .direct = "owned.ts" }, .capture_export_effects = true } },
    );
    defer session.deinit();
    try session.complete();
    var contract = try session.extractContract("owned.ts");
    errdefer contract.deinit(allocator);
    return .{
        .contract = contract,
        .export_effects = session.takeExportEffects() orelse return error.ExportEffectsMissing,
    };
}

test "ModuleAnalysisSession results survive every borrowed input" {
    const allocator = testing.allocator;
    var extraction = try extractOwnedSessionResultsForTest(allocator);
    defer extraction.deinit(allocator);
    try testing.expectEqualStrings("owned.ts", extraction.contract.handler.path);
    switch (extraction.export_effects.?.lookup("sibling")) {
        .callable => |row| try testing.expect(!row.deterministic),
        .data, .blocked => return error.CallableExportExpected,
    }
}

test "ModuleAnalysisSession runs a custom callback only during extraction" {
    const allocator = testing.allocator;
    var source_owner: source_frontend_mod.DirectCheckSource = undefined;
    try source_owner.initInPlace(allocator, allocator, "function handler(req) { return Response.text('ok'); }\n", "custom.ts");
    defer source_owner.deinit();
    const accepted = source_owner.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    const parsed = ParsedModule.fromTypedExisting(accepted.ir_view, accepted.root, accepted.atoms, accepted.type_store);
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initSoundExtraction(allocator, parsed, .{
        .strict = false,
        .source_types = .{ .direct = "custom.ts" },
        .module_scan = rejectingModuleScan,
        .capture_export_effects = true,
    });
    defer analysis.deinit();

    try analysis.complete();
    try testing.expectError(error.TestModuleScanRan, analysis.extractContract("custom.ts"));
    try testing.expect(analysis.resolved.?.type_checker != null);
    try testing.expect(analysis.contract_facts == null);
    try testing.expect(analysis.takeExportEffects() == null);
    try testing.expectError(
        error.ContractExtractionAlreadyAttempted,
        analysis.extractContract("custom.ts"),
    );
}

test "ModuleAnalysisSession keeps resolution and contract facts distinct" {
    const allocator = testing.allocator;
    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:owner-test",
        \\  "exports": [{ "name": "lookup", "effect": "read", "returns": "result" }]
        \\}
    ;
    var manifest = try @import("zts-engine").module_manifest.parse(allocator, manifest_json);
    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    registry.register(manifest) catch |err| {
        manifest.deinit(allocator);
        return err;
    };

    const source =
        \\import { lookup } from "zttp-ext:owner-test";
        \\function handler(req) { return Response.text("ok"); }
    ;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var js_parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer js_parser.deinit();
    js_parser.setAtomTable(&atoms);
    const root = try js_parser.parse();
    const view = IrView.fromIRStore(&js_parser.nodes, &js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, root, &atoms);

    var registry_analysis: ModuleAnalysisSession = .{};
    try registry_analysis.initSoundExtraction(allocator, parsed, .{
        .strict = false,
        .manifest_registry = &registry,
    });
    defer registry_analysis.deinit();
    try registry_analysis.complete();
    var registry_contract = try registry_analysis.extractContract("registry.ts");
    defer registry_contract.deinit(allocator);
    try testing.expectEqual(@as(usize, 1), registry_contract.modules.items.len);
    try testing.expectEqualStrings("zttp-ext:owner-test", registry_contract.modules.items[0]);

    var explicit_facts = try buildModuleFacts(allocator, parsed, null);
    defer explicit_facts.deinit();
    var explicit_analysis: ModuleAnalysisSession = .{};
    try explicit_analysis.initSoundExtraction(allocator, parsed, .{
        .strict = false,
        .manifest_registry = &registry,
        .module_facts = &explicit_facts,
    });
    try explicit_analysis.complete();
    var explicit_contract = try explicit_analysis.extractContract("explicit.ts");
    try testing.expectEqual(@as(usize, 0), explicit_contract.modules.items.len);
    explicit_contract.deinit(allocator);
    explicit_analysis.deinit();
    try testing.expectEqual(@as(usize, 1), explicit_facts.imports.items.len);
}

test "CheckedModule does not complete a verifier pass after allocation failure" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "function handler(req) {}\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null, .strict = false });
    defer resolved.deinit();
    const handler_func = handler_function_mod.findHandlerFunction(view, parsed_state.root) orelse
        return error.HandlerNotFound;

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var checked = try CheckedModule.init(failing.allocator(), &resolved, .{});
    defer checked.deinit();
    try testing.expectError(error.OutOfMemory, checked.runVerifier(handler_func));
    try testing.expect(!checked.verifierCompleted());
}

test "CheckedModule rejects a TypePool poisoned after resolve" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "function handler(req) { return Response.text('ok'); }\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var storage: TypeEnvStorage = .{};
    try storage.initWithSource(allocator, .omitted);
    defer storage.deinit(allocator);

    var resolved = try resolve(allocator, parsed, .{ .type_env = storage.envPtr(), .strict = false });
    defer resolved.deinit();
    const handler_func = handler_function_mod.findHandlerFunction(view, parsed_state.root) orelse
        return error.HandlerNotFound;

    const record = storage.pool.addRecord(allocator, &.{.{
        .name_start = 0,
        .name_len = 0,
        .type_idx = storage.pool.idx_string,
        .optional = false,
    }});
    try storage.pool.ensureHealthy();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    _ = storage.pool.makeReadonly(failing.allocator(), record);

    var checked = try CheckedModule.init(allocator, &resolved, .{});
    defer checked.deinit();
    try testing.expectError(error.OutOfMemory, checked.runVerifier(handler_func));
}

test "CheckedModule runs verifier and flow independently or together" {
    const allocator = testing.allocator;
    const source = "function handler(req) { return Response.text('ok'); }\n";
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null, .strict = false });
    defer resolved.deinit();
    const handler_func = handler_function_mod.findHandlerFunction(view, parsed_state.root) orelse
        return error.HandlerNotFound;

    var verifier_only = try CheckedModule.init(allocator, &resolved, .{});
    defer verifier_only.deinit();
    try testing.expectEqual(@as(u32, 0), try verifier_only.runVerifier(handler_func));
    try testing.expect(verifier_only.verifierCompleted());
    try testing.expect(!verifier_only.flowCompleted());

    var flow_only = try CheckedModule.init(allocator, &resolved, .{});
    defer flow_only.deinit();
    try testing.expectEqual(@as(u32, 0), try flow_only.runFlow(handler_func));
    try testing.expect(!flow_only.verifierCompleted());
    try testing.expect(flow_only.flowCompleted());

    var both = try CheckedModule.init(allocator, &resolved, .{});
    defer both.deinit();
    _ = try both.runVerifier(handler_func);
    _ = try both.runFlow(handler_func);
    try testing.expect(both.verifierCompleted());
    try testing.expect(both.flowCompleted());
}

test "CheckedModule rejects completed and failed pass retries" {
    const allocator = testing.allocator;
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) { return Response.text('ok'); }
    ;
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null, .strict = false });
    defer resolved.deinit();
    const handler_func = handler_function_mod.findHandlerFunction(view, parsed_state.root) orelse
        return error.HandlerNotFound;

    var completed = try CheckedModule.init(allocator, &resolved, .{});
    defer completed.deinit();
    _ = try completed.runVerifier(handler_func);
    _ = try completed.runFlow(handler_func);
    try testing.expectError(error.PassAlreadyRun, completed.runVerifier(handler_func));
    try testing.expectError(error.PassAlreadyRun, completed.runFlow(handler_func));

    var verifier_failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var failed_verifier = try CheckedModule.init(verifier_failing.allocator(), &resolved, .{});
    defer failed_verifier.deinit();
    try testing.expectError(error.OutOfMemory, failed_verifier.runVerifier(handler_func));
    try testing.expect(verifier_failing.has_induced_failure);
    try testing.expectError(error.PassAlreadyRun, failed_verifier.runVerifier(handler_func));
    try testing.expect(!failed_verifier.verifierCompleted());

    var flow_failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var failed_flow = try CheckedModule.init(flow_failing.allocator(), &resolved, .{});
    defer failed_flow.deinit();
    try testing.expectError(error.OutOfMemory, failed_flow.runFlow(handler_func));
    try testing.expect(flow_failing.has_induced_failure);
    try testing.expectError(error.PassAlreadyRun, failed_flow.runFlow(handler_func));
    try testing.expect(!failed_flow.flowCompleted());
}

test "missing handler leaves checked passes incomplete" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const value = true;\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null, .strict = false });
    defer resolved.deinit();

    try testing.expect(handler_function_mod.findHandlerFunction(view, parsed_state.root) == null);
    var checked = try CheckedModule.init(allocator, &resolved, .{});
    defer checked.deinit();
    try testing.expect(!checked.verifierCompleted());
    try testing.expect(!checked.flowCompleted());
}

fn completedFlowProperties(checked: *const CheckedModule) !flow_checker_mod.FlowProperties {
    if (!checked.flowCompleted()) return error.FlowNotCompleted;
    return checked.flow_checker.getProperties();
}

test "flow projection requires completion and preserves leaking and safe results" {
    const allocator = testing.allocator;
    const leaking_source =
        \\import { env } from "zttp:env";
        \\function handler(req) { return Response.json({ value: env("SECRET") }); }
    ;
    var leaking_state = try parseSourceForTest(allocator, leaking_source);
    defer leaking_state.js_parser.deinit();
    const leaking_view = IrView.fromIRStore(&leaking_state.js_parser.nodes, &leaking_state.js_parser.constants);
    const leaking_parsed = ParsedModule.fromExisting(leaking_view, leaking_state.root, null);
    var leaking_resolved = try resolve(allocator, leaking_parsed, .{ .type_env = null, .strict = false });
    defer leaking_resolved.deinit();
    const leaking_handler = handler_function_mod.findHandlerFunction(leaking_view, leaking_state.root) orelse
        return error.HandlerNotFound;
    var leaking = try CheckedModule.init(allocator, &leaking_resolved, .{});
    defer leaking.deinit();

    try testing.expectError(error.FlowNotCompleted, completedFlowProperties(&leaking));
    _ = try leaking.runFlow(leaking_handler);
    try testing.expect(!(try completedFlowProperties(&leaking)).no_secret_leakage);

    const safe_source = "function handler(req) { return Response.json({ value: 'safe' }); }\n";
    var safe_state = try parseSourceForTest(allocator, safe_source);
    defer safe_state.js_parser.deinit();
    const safe_view = IrView.fromIRStore(&safe_state.js_parser.nodes, &safe_state.js_parser.constants);
    const safe_parsed = ParsedModule.fromExisting(safe_view, safe_state.root, null);
    var safe_resolved = try resolve(allocator, safe_parsed, .{ .type_env = null, .strict = false });
    defer safe_resolved.deinit();
    const safe_handler = handler_function_mod.findHandlerFunction(safe_view, safe_state.root) orelse
        return error.HandlerNotFound;
    var safe = try CheckedModule.init(allocator, &safe_resolved, .{});
    defer safe.deinit();
    _ = try safe.runFlow(safe_handler);
    try testing.expect((try completedFlowProperties(&safe)).no_secret_leakage);
}

test "pipeline.resolve runs BoolChecker on clean source" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const x = true;\nconst y = !x;\n");
    defer parsed_state.js_parser.deinit();

    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null });
    defer resolved.deinit();

    try testing.expectEqual(@as(u32, 0), resolved.bool_error_count);
    try testing.expectEqual(@as(u32, 0), resolved.typeErrorCount());
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
}

test "pipeline.resolve flags pointless object truthy condition" {
    const allocator = testing.allocator;
    // Mirror bool_checker.zig:2258 — object literal in `if` is always truthy.
    const source: []const u8 = "function f() { if ({}) { let x = 1; } }";

    var js_parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer js_parser.deinit();
    const root = try js_parser.parse();
    const ir_view = IrView.fromIRStore(&js_parser.nodes, &js_parser.constants);

    const parsed = ParsedModule.fromExisting(ir_view, root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null });
    defer resolved.deinit();

    // One object-literal condition gives one diagnostic, as the bool checker's
    // own `if ({})` test pins.
    try testing.expectEqual(@as(u32, 1), resolved.bool_error_count);
    try testing.expectEqual(@as(usize, 1), resolved.boolDiagnostics().len);
    try testing.expectEqual(bool_checker_mod.DiagnosticKind.condition_not_boolean, resolved.boolDiagnostics()[0].kind);
}

test "pipeline.resolve rejects optional module value in boolean context" {
    const allocator = testing.allocator;
    const source =
        \\import { env } from "zttp:env";
        \\const secret = env("TOKEN");
        \\function check() { if (!secret) { const missing = true; } }
    ;
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);
    try storage.initWithSource(allocator, .omitted);

    var resolved = try resolve(allocator, parsed, .{
        .type_env = storage.envPtr(),
        .strict = false,
    });
    defer resolved.deinit();

    try testing.expectEqual(@as(u32, 1), resolved.bool_error_count);
    try testing.expectEqual(bool_checker_mod.DiagnosticKind.not_operand_not_boolean, resolved.boolDiagnostics()[0].kind);
}

test "pipeline.resolve runs strict checker without type context" {
    const allocator = testing.allocator;
    const source: []const u8 = "function handler(req) { let x = 1; return Response.json({ x: x }); }";

    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();

    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var resolved = try resolve(allocator, parsed, .{ .type_env = null });
    defer resolved.deinit();

    try testing.expect(resolved.strict_checker != null);
    // Rules (docs/ts-restrictions.md): ZTS601 (unannotated handler) and ZTS604 (avoidable `let x = 1`).
    try testing.expectEqual(@as(u32, 2), resolved.strict_error_count);
    const strict_diags = resolved.strictDiagnostics();
    try testing.expectEqual(@as(usize, 2), strict_diags.len);
    try testing.expectEqual(strict_checker_mod.DiagnosticKind.missing_public_annotation, strict_diags[0].kind);
    try testing.expectEqual(strict_checker_mod.DiagnosticKind.avoidable_let, strict_diags[1].kind);
}

test "extractContract accepts authored TypeScript and honors strict opt out" {
    const source =
        \\function handler(req: Request): Response {
        \\  let message: string = "ok";
        \\  return Response.text(message);
        \\}
    ;

    var contract = try extractContract(testing.allocator, source, "handler.ts", .{
        .strict = false,
    });
    defer contract.deinit(testing.allocator);

    try testing.expectEqualStrings("handler.ts", contract.handler.path);
}

test "extractContract serializes a literal env name exactly" {
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  const token = env("API_TOKEN");
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "env.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "env": {
        \\    "literal": ["API_TOKEN"],
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract names the response that holds data of unknown origin" {
    const source =
        \\import { cacheGet } from "zttp:cache";
        \\
        \\function handler(req: Request): Response {
        \\  const hit = cacheGet("ns", "k");
        \\  return Response.text(hit ?? "none");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "handler.ts", .{ .strict = false, .flow = true });
    defer contract.deinit(testing.allocator);

    const cause = contract.property_provenance.causeFor("no_secret_leakage") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("data of unknown origin, such as a cache or SQL read", cause.snippet);
    try testing.expectEqual(@as(u32, 5), cause.line);
    try testing.expectEqual(@as(u32, 23), cause.column);
    try testing.expect(cause.file == null);
}

// A session with no flow modules cannot follow a call into an imported file.
test "ModuleAnalysisSession extraction names the code that the flow analysis cannot follow" {
    const allocator = testing.allocator;
    const source =
        \\import { helper } from "./dep.ts";
        \\function handler(req: Request): Response {
        \\  return Response.text(helper());
        \\}
    ;
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, "handler.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var parsed = ParsedModule.fromAdmittedParser(&frontend.parser, accepted.root, accepted.atoms, "handler.ts");
    parsed.scopes = &frontend.parser.scopes;

    var session: ModuleAnalysisSession = .{};
    try session.initSoundExtraction(allocator, parsed, .{ .strict = false, .flow = true });
    defer session.deinit();
    try session.complete();
    var contract = try session.extractContract("handler.ts");
    defer contract.deinit(allocator);

    const cause = contract.property_provenance.causeFor("no_secret_leakage") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("code that the flow analysis cannot follow", cause.snippet);
    try testing.expectEqual(@as(u32, 1), cause.line);
}

test "extractContract reads an env name through const links" {
    const source =
        \\import { env } from "zttp:env";
        \\const A = "PUBLIC_NAME";
        \\const B = A;
        \\const C = B;
        \\function handler(req: Request): Response {
        \\  const token = env(C);
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "env-const.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "env": {
        \\    "literal": ["PUBLIC_NAME"],
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract keeps an env name dynamic for a sibling parameter, a let, a call, and a long chain" {
    const dynamic_env =
        \\  "env": {
        \\    "literal": [],
        \\    "dynamic": true
        \\  },
    ;
    const sources = [_][]const u8{
        "import { env } from \"zttp:env\";\nfunction a() { const K = \"N\"; return K; }\nfunction b(K: string) { return env(K); }\nfunction handler(req: Request): Response { return Response.text(String(b(\"x\"))); }\n",
        "import { env } from \"zttp:env\";\nfunction handler(req: Request): Response { let K = \"N\"; const v = env(K); return Response.text(\"ok\"); }\n",
        "import { env } from \"zttp:env\";\nfunction name(): string { return \"N\"; }\nconst K = name();\nfunction handler(req: Request): Response { const v = env(K); return Response.text(\"ok\"); }\n",
        "import { env } from \"zttp:env\";\nconst A = \"N\";\nconst B = A;\nconst C = B;\nconst D = C;\nconst E = D;\nconst F = E;\nconst G = F;\nconst H = G;\nconst I = H;\nfunction handler(req: Request): Response { const v = env(I); return Response.text(\"ok\"); }\n",
    };
    for (sources) |source| {
        var contract = try extractContract(testing.allocator, source, "env-dynamic.ts", .{ .strict = false });
        defer contract.deinit(testing.allocator);
        try expectSerializedContractFragment(&contract, dynamic_env);
    }
}

test "extractContract follows eight const links to the literal" {
    const source =
        \\import { env } from "zttp:env";
        \\const A = "PUBLIC_NAME";
        \\const B = A;
        \\const C = B;
        \\const D = C;
        \\const E = D;
        \\const F = E;
        \\const G = F;
        \\const H = G;
        \\function handler(req: Request): Response {
        \\  const token = env(H);
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "env-eight.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "env": {
        \\    "literal": ["PUBLIC_NAME"],
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract reads an egress URL through const links" {
    const source =
        \\import { fetch } from "zttp:fetch";
        \\const URL = "https://api.example.com/v1/x";
        \\function handler(req: Request): Response {
        \\  const result = fetch(URL);
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "egress-const.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "egress": {
        \\    "endpoints": ["https://api.example.com:443"],
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract serializes a literal schema exactly" {
    const source =
        \\import { schemaCompile } from "zttp:validate";
        \\schemaCompile("Input", "{\"type\":\"string\"}");
        \\function handler(req: Request): Response {
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "schema.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\    "schemas": [
        \\      {
        \\        "name": "Input",
        \\        "schema": {"type":"string"}
        \\      }
        \\    ],
    );
}

test "extractContract serializes a literal egress destination exactly" {
    const source =
        \\import { fetch } from "zttp:fetch";
        \\function handler(req: Request): Response {
        \\  const result = fetch("https://weather.example/v1/forecast");
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "egress.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "egress": {
        \\    "endpoints": ["https://weather.example:443"],
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract serializes literal rate limiting exactly" {
    const source =
        \\import { rateCheck } from "zttp:ratelimit";
        \\function handler(req: Request): Response {
        \\  const allowed = rateCheck("login-attempts", 5, 60);
        \\  if (!allowed.ok) { return Response.text("slow down", { status: 429 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "literal-rate.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "rateLimiting": {
        \\    "namespace": "login-attempts",
        \\    "dynamic": false
        \\  },
    );
}

test "extractContract serializes computed rate limiting exactly" {
    const source =
        \\import { rateCheck } from "zttp:ratelimit";
        \\function handler(req: Request): Response {
        \\  const key = req.headers["x-forwarded-for"] ?? "anon";
        \\  const allowed = rateCheck(key, 5, 60);
        \\  if (!allowed.ok) { return Response.text("slow down", { status: 429 }); }
        \\  return Response.text("ok");
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "computed-rate.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    try expectSerializedContractFragment(&contract,
        \\  "rateLimiting": {
        \\    "namespace": "",
        \\    "dynamic": true
        \\  },
    );
}

test "extractContract proves static POST-only routes and records their order" {
    const source =
        \\import { routerMatch } from "zttp:router";
        \\function create(req: Request): Response { return Response.text("ok"); }
        \\const routes = {
        \\  "POST /orders": create,
        \\  "POST /orders/:id": create,
        \\};
        \\function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "post-routes.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    const properties = contract.properties orelse return error.PropertiesMissing;
    try testing.expectEqual(true, properties.post_only);
    try testing.expectEqual(@as(usize, 2), contract.api.routes.items.len);
    try testing.expectEqualStrings("POST", contract.api.routes.items[0].method);
    try testing.expectEqualStrings("/orders", contract.api.routes.items[0].path);
    try testing.expectEqualStrings("POST", contract.api.routes.items[1].method);
    try testing.expectEqualStrings("/orders/:id", contract.api.routes.items[1].path);
    try expectSerializedContractFragment(&contract,
        \\        "method": "POST",
        \\        "path": "/orders/:id",
    );
}

test "typed mixed route contract preserves every ordered route" {
    const source =
        \\import { routerMatch } from "zttp:router";
        \\function create(req: Request): Response { return Response.text("ok"); }
        \\const routes = {
        \\  "POST /orders": create,
        \\  "GET /orders/:id": create,
        \\  "POST /orders/archive": create,
        \\};
        \\function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    ;
    var contract = try extractContract(testing.allocator, source, "mixed-routes.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);

    const properties = contract.properties orelse return error.PropertiesMissing;
    try testing.expectEqual(false, properties.post_only);
    try testing.expectEqual(@as(usize, 3), contract.api.routes.items.len);
    try testing.expectEqualStrings("POST", contract.api.routes.items[0].method);
    try testing.expectEqualStrings("/orders", contract.api.routes.items[0].path);
    try testing.expectEqualStrings("GET", contract.api.routes.items[1].method);
    try testing.expectEqualStrings("/orders/:id", contract.api.routes.items[1].path);
    try testing.expectEqualStrings("POST", contract.api.routes.items[2].method);
    try testing.expectEqualStrings("/orders/archive", contract.api.routes.items[2].path);
    try expectSerializedContractFragment(&contract,
        \\        "method": "POST",
        \\        "path": "/orders/archive",
    );
}

test "extractContract validates an admitted nominal constructor" {
    const source =
        \\import type { Nominal } from "zttp:core";
        \\import { nominal } from "zttp:core";
        \\declare const idBrand: unique symbol;
        \\type Id = Nominal<string, typeof idBrand>;
        \\function handler(req: Request): Response {
        \\  const id: Id = nominal<Id>("u1");
        \\  return Response.text(String(id));
        \\}
    ;

    var contract = try extractContract(testing.allocator, source, "handler.ts", .{
        .strict = false,
    });
    defer contract.deinit(testing.allocator);
    try testing.expectEqualStrings("handler.ts", contract.handler.path);
}

test "fluent match callback results keep boolean and effect facts" {
    const source =
        \\import { match } from "zttp:core";
        \\import { ulid } from "zttp:id";
        \\function handler(req: Request): Response {
        \\  if (match(req.method).with("GET", (): boolean => true).otherwise((): boolean => false)) {
        \\    return match(req.url)
        \\      .with("/id", (): Response => Response.text(ulid()))
        \\      .otherwise((): Response => Response.text("ok"));
        \\  }
        \\  return Response.text("other");
        \\}
    ;

    var contract = try extractContract(testing.allocator, source, "handler.ts", .{
        .strict = false,
    });
    defer contract.deinit(testing.allocator);

    const properties = contract.properties orelse return error.PropertiesMissing;
    try testing.expect(!properties.deterministic);
}

test "HandlerAnalyzer extracts static URL guards" {
    const allocator = testing.allocator;
    const source =
        \\function handler(request: Request): Response {
        \\  const url = request.url;
        \\  if (url === "/api/a") { return Response.json({ ok: true }); }
        \\  if (url === "/api/b") { return Response.text("plain"); }
        \\  return Response.json({ error: "nf" }, { status: 404 });
        \\}
    ;

    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/handler-analyzer-routes.ts"),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();

    const ir_view = analysis.parsed.ir_view;
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;
    var analyzer = handler_analyzer_mod.HandlerAnalyzer.init(allocator, ir_view, &atoms);
    defer analyzer.deinit();

    const dispatch = (try analyzer.analyze(handler_fn)) orelse return error.PatternDispatchMissing;
    defer {
        dispatch.deinit();
        allocator.destroy(dispatch);
    }

    try testing.expectEqual(@as(usize, 2), dispatch.patterns.len);
    try testing.expectEqual(PatternType.exact, dispatch.patterns[0].pattern_type);
    try testing.expectEqualStrings("/api/a", dispatch.patterns[0].url_bytes);
    try testing.expectEqualStrings("{\"ok\":true}", dispatch.patterns[0].static_body);
    try testing.expectEqual(PatternType.exact, dispatch.patterns[1].pattern_type);
    try testing.expectEqualStrings("/api/b", dispatch.patterns[1].url_bytes);
    try testing.expectEqualStrings("plain", dispatch.patterns[1].static_body);
}

test "HandlerAnalyzer does not fast-path match-object arms that constrain method" {
    const allocator = testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(request: Request): Response {
        \\  const url = request.url;
        \\  return match(request)
        \\    .with({ method: "POST", path: "/echo" }, () => Response.json({ ok: true }))
        \\    .otherwise(() => Response.json({ error: "nf" }, { status: 404 }));
        \\}
    ;

    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/handler-analyzer-method.ts"),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();

    const ir_view = analysis.parsed.ir_view;
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;
    var analyzer = handler_analyzer_mod.HandlerAnalyzer.init(allocator, ir_view, &atoms);
    defer analyzer.deinit();

    if (try analyzer.analyze(handler_fn)) |dispatch| {
        defer {
            dispatch.deinit();
            allocator.destroy(dispatch);
        }
        for (dispatch.patterns) |pattern| {
            try testing.expect(!std.mem.eql(u8, pattern.url_bytes, "/echo"));
        }
    }
}

test "HandlerAnalyzer does not fast-path ambiguous fluent callback returns" {
    const allocator = testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(request: Request): Response {
        \\  const url = request.url;
        \\  return match(url)
        \\    .with("/api/a", () => {
        \\      if (request.method === "GET") { return Response.text("get"); }
        \\      return Response.text("other");
        \\    })
        \\    .otherwise(() => Response.text("missing", { status: 404 }));
        \\}
    ;

    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/handler-analyzer-ambiguous.ts"),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();

    const ir_view = analysis.parsed.ir_view;
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;
    var analyzer = handler_analyzer_mod.HandlerAnalyzer.init(allocator, ir_view, &atoms);
    defer analyzer.deinit();

    try testing.expect((try analyzer.analyze(handler_fn)) == null);
}

test "fluent matching on another local does not publish a URL dispatch table" {
    const allocator = testing.allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function handler(request: Request): Response {
        \\  const url = request.url;
        \\  const subject = request.method;
        \\  return match(subject)
        \\    .with("/api/a", () => Response.text("matched"))
        \\    .otherwise(() => Response.text("unmatched"));
        \\}
    ;

    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/handler-analyzer-subject.ts"),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();

    const ir_view = analysis.parsed.ir_view;
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;
    var analyzer = handler_analyzer_mod.HandlerAnalyzer.init(allocator, ir_view, &atoms);
    defer analyzer.deinit();

    const dispatch = try analyzer.analyze(handler_fn);
    defer if (dispatch) |table| {
        table.deinit();
        allocator.destroy(table);
    };
    try testing.expectEqual(@as(@TypeOf(dispatch), null), dispatch);
}

test "fluent callback analysis propagates allocation failures" {
    const source =
        \\import { match } from "zttp:core";
        \\type Input = { kind: "a" | "b"; value: number };
        \\function render(value: Input): string {
        \\  return match(value)
        \\    .with({ kind: "a" }, (selected: Input): string => String(selected.value))
        \\    .otherwise((remaining: Input): string => String(remaining.value));
        \\}
    ;
    const Run = struct {
        fn analyze(allocator: std.mem.Allocator, text: []const u8) !void {
            var atoms = AtomTable.init(testing.allocator);
            defer atoms.deinit();
            var parser = try parser_mod.JsParser.initAdmission(testing.allocator, testing.allocator, text, .compile);
            defer parser.deinit();
            parser.setAtomTable(&atoms);
            const root = try parser.parse();
            const parsed = ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/allocation-match.ts");
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(allocator, parsed, .{
                .source_types = .{ .direct = "/app/allocation-match.ts" },
                .strict = false,
            });
            defer analysis.deinit();
            try analysis.complete();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.analyze, .{source});
}

test "fluent match callback retains routed request and schema facts" {
    const source =
        \\import { match } from "zttp:core";
        \\import { routerMatch } from "zttp:router";
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\schemaCompile("Input", "{\\\"type\\\":\\\"object\\\",\\\"properties\\\":{}}");
        \\function create(req: Request): Response {
        \\  return match(req)
        \\    .with({ method: "POST" }, (selected: Request): Response => {
        \\      const id = selected.query.id;
        \\      const body = validateJson("Input", selected.body ?? "");
        \\      return Response.json({ id: id, ok: body.ok });
        \\    })
        \\    .otherwise((): Response => Response.text("method", { status: 405 }));
        \\}
        \\const routes = { "POST /items": create };
        \\function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    var contract = try extractContract(testing.allocator, source, "handler.ts", .{
        .strict = false,
    });
    defer contract.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), contract.api.routes.items.len);
    const route = contract.api.routes.items[0];
    try testing.expectEqual(@as(usize, 1), route.query_params.items.len);
    try testing.expectEqualStrings("id", route.query_params.items[0].name);
    try testing.expectEqual(@as(usize, 1), route.request_schema_refs.items.len);
    try testing.expectEqualStrings("Input", route.request_schema_refs.items[0]);
}

test "extractContract preserves single-file custom callback output" {
    const allocator = testing.allocator;
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req: Request): Response {
        \\  const value = env("TOKEN");
        \\  return Response.json({ value: value });
        \\}
    ;
    const Callback = struct {
        var call_count: usize = 0;

        fn scan(_: IrView) anyerror!void {
            call_count += 1;
        }
    };

    var default_contract = try extractContract(allocator, source, "handler.ts", .{
        .strict = false,
    });
    defer default_contract.deinit(allocator);

    Callback.call_count = 0;
    var custom_contract = try extractContract(allocator, source, "handler.ts", .{
        .strict = false,
        .module_scan = Callback.scan,
    });
    defer custom_contract.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), Callback.call_count);
    try expectStringSlices(&.{"TOKEN"}, custom_contract.env.literal.items);
    try expectStringSlices(&.{"zttp:env"}, custom_contract.modules.items);

    const default_json = try serializeContractForTest(allocator, &default_contract);
    defer allocator.free(default_json);
    const custom_json = try serializeContractForTest(allocator, &custom_contract);
    defer allocator.free(custom_json);
    try testing.expectEqualStrings(default_json, custom_json);
}

test "extractContract rejects boolean diagnostics with strict disabled" {
    const source =
        \\function handler(req: Request): Response { if ({}) { const unreachable: boolean = true; } return Response.text("ok"); }
    ;

    try testing.expectError(
        error.SoundModeViolation,
        extractContract(testing.allocator, source, "handler.ts", .{
            .strict = false,
        }),
    );
}

test "extractContract refuses a virtual entry path and an unmapped extension" {
    const allocator = testing.allocator;
    const typed_source =
        \\function handler(req: Request): Response {
        \\  const port: number = "bad";
        \\  return Response.text(String(port));
        \\}
    ;

    try testing.expectError(
        error.SoundModeViolation,
        extractContract(allocator, typed_source, "typed-entry.ts", .{ .strict = false }),
    );

    try testing.expectError(
        error.UnsupportedSourceExtension,
        extractContract(allocator, "function handler(req) { return Response.text(\"ok\"); }", "<untyped-entry>", .{ .strict = false }),
    );

    try testing.expectError(
        error.UnsupportedSourceExtension,
        extractContract(allocator, "function handler(req) { return Response.text(\"ok\"); }", "mapped-entry.js", .{ .strict = false }),
    );
}

test "extractContract keeps dependency annotations outside entry typing" {
    const source =
        \\import { request } from "./typed-bad.ts";
        \\function handler(req) { return Response.text("ok"); }
    ;

    var contract = try extractContract(testing.allocator, source, "/baseline/type-entry.ts", .{
        .strict = false,
        .read_file = readGraphBaselineFile,
    });
    defer contract.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), contract.egress.endpoints.items.len);
    try testing.expectEqualStrings(
        "https://typed-dependency.example:443",
        contract.egress.endpoints.items[0],
    );
}

test "extractContract applies entry types in a module graph" {
    const source =
        \\import { helper } from "./dep.ts";
        \\function handler(req: Request): Response {
        \\  const port: number = "bad";
        \\  return Response.text(helper() + String(port));
        \\}
    ;

    try testing.expectError(
        error.SoundModeViolation,
        extractContract(testing.allocator, source, "/source-selection/entry.ts", .{
            .strict = false,
            .read_file = readSourceSelectionGraphFile,
        }),
    );
}

test "extractContract preserves graph callback order and merged contract bytes" {
    const allocator = testing.allocator;
    const source =
        \\import { left } from "./left.ts";
        \\import { right } from "./right.ts";
        \\import { fetch } from "zttp:fetch";
        \\function handler(req: Request): Response {
        \\  left();
        \\  right();
        \\  return fetchSync("https://entry.example/a");
        \\}
    ;
    const options = ExtractContractOptions{
        .strict = false,
        .module_scan = recordGraphModuleScan,
        .read_file = readGraphBaselineFile,
    };

    var success_probe = GraphCallbackProbe{};
    active_graph_callback_probe = &success_probe;
    defer active_graph_callback_probe = null;
    var custom_contract = try extractContract(allocator, source, "/baseline/entry.ts", options);
    active_graph_callback_probe = null;
    defer custom_contract.deinit(allocator);

    try testing.expectEqual(@as(usize, 4), success_probe.count);
    try testing.expectEqualSlices(
        GraphCallbackModule,
        &.{ .shared, .left, .right, .entry },
        success_probe.modules[0..success_probe.count],
    );
    try expectStringSlices(
        &.{
            "https://shared.example:443",
            "https://left.example:443",
            "https://right.example:443",
            "https://entry.example:443",
        },
        custom_contract.egress.endpoints.items,
    );
    try expectStringSlices(&.{"LEFT_TOKEN"}, custom_contract.env.literal.items);
    try expectStringSlices(&.{"RIGHT_CACHE"}, custom_contract.cache.namespaces.items);

    var default_contract = try extractContract(allocator, source, "/baseline/entry.ts", .{
        .strict = false,
        .read_file = readGraphBaselineFile,
    });
    defer default_contract.deinit(allocator);
    const custom_json = try serializeContractForTest(allocator, &custom_contract);
    defer allocator.free(custom_json);
    const default_json = try serializeContractForTest(allocator, &default_contract);
    defer allocator.free(default_json);
    try testing.expectEqualStrings(default_json, custom_json);

    var refusal_probe = GraphCallbackProbe{ .fail_after = 2 };
    active_graph_callback_probe = &refusal_probe;
    try testing.expectError(
        error.GraphCallbackRefused,
        extractContract(allocator, source, "/baseline/entry.ts", options),
    );
    try testing.expectEqual(@as(usize, 2), refusal_probe.count);
    try testing.expectEqualSlices(
        GraphCallbackModule,
        &.{ .shared, .left },
        refusal_probe.modules[0..refusal_probe.count],
    );
}

test "loaded graph corrects entry effects before merge" {
    const allocator = testing.allocator;
    const entry_source =
        \\import { mutate } from "./dep.ts";
        \\function handler(req) { mutate(); return Response.text("ok"); }
    ;
    var graph = modules_mod.ModuleGraph.init(allocator);
    defer graph.deinit();
    try graph.build("/effects/entry.ts", entry_source, readSiblingEffectFile);

    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var strings = string_mod.StringTable.init(allocator);
    defer strings.deinit();
    var compiler = modules_mod.ModuleCompiler.init(allocator, &atoms, &strings);
    var compiled = try compiler.compileAll(&graph);
    defer compiled.deinit();
    defer {
        for (compiled.codegens) |*codegen| codegen.freeOwnedConstantPayloads();
    }

    const profiles = [_]ModuleAnalysisSession.Profile{ .contract_only, .sound_extraction };
    for (profiles) |profile| {
        var merged = try handler_contract_mod.initMergedContract(allocator, "/effects/entry.ts");
        defer merged.deinit(allocator);
        var loaded: std.ArrayList(LoadedModuleEffects) = .empty;
        defer {
            for (loaded.items) |*item| item.deinit(allocator);
            loaded.deinit(allocator);
        }

        for (compiled.modules, compiled.parsers, 0..) |module, *parser, index| {
            const graph_index = graph.execution_order[index];
            const graph_module = &graph.module_list.items[graph_index];
            const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
            const parsed = ParsedModule.fromExisting(view, module.root, &atoms);
            var analysis: ModuleAnalysisSession = .{};
            const extraction_opts = ExtractContractOptions{
                .strict = false,
                .capture_export_effects = true,
            };
            if (profile == .contract_only) {
                try analysis.initContractOnly(allocator, parsed, .{ .extraction = extraction_opts });
            } else {
                try analysis.initSoundExtraction(allocator, parsed, extraction_opts);
            }
            defer analysis.deinit();
            try analysis.complete();

            const imported = try importedEffectsForLoadedModule(
                allocator,
                &graph,
                graph_index,
                try analysis.facts(),
                loaded.items,
            );
            defer allocator.free(imported);
            try analysis.setImportedEffects(imported);

            var contract = try analysis.extractContract(graph_module.path);
            defer contract.deinit(allocator);
            const is_entry = index == compiled.modules.len - 1;
            if (is_entry) {
                const properties = contract.properties orelse return error.PropertiesMissing;
                try testing.expect(!properties.read_only);
                try testing.expect(!properties.stateless);
            }
            try handler_contract_mod.mergeModuleContract(allocator, &merged, &contract, is_entry);

            var effects = analysis.takeExportEffects() orelse return error.ExportEffectsMissing;
            loaded.append(allocator, .{
                .graph_index = graph_index,
                .effects = effects,
            }) catch |err| {
                effects.deinit(allocator);
                return err;
            };
        }
        try testing.expect(merged.properties == null);
    }
}

test "extractContract merges capabilities from relative imports" {
    const allocator = testing.allocator;
    const file_io = @import("zts-engine").file_io;

    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];

    const dependency_path = try allocator.print("{s}/dependency.ts", .{dir});
    defer allocator.free(dependency_path);
    try file_io.writeFile(
        allocator,
        dependency_path,
        "export function request() { return fetchSync('http://localhost:1'); }",
    );

    const entry_path = try allocator.print("{s}/entry.ts", .{dir});
    defer allocator.free(entry_path);
    const source =
        "import { request } from './dependency.ts'; function handler(req) { return request(req, undefined); }";

    var contract = try extractContract(allocator, source, entry_path, .{
        .strict = false,
        .read_file = file_io.readFileForModuleGraph,
    });
    defer contract.deinit(allocator);

    try testing.expectEqual(@as(usize, 1), contract.egress.endpoints.items.len);
    try testing.expectEqualStrings("http://localhost:1", contract.egress.endpoints.items[0]);

    try file_io.writeFile(
        allocator,
        dependency_path,
        "export function request() { if ({}) { const unreachable = true; } return fetchSync('http://localhost:1'); }",
    );
    try testing.expectError(
        error.SoundModeViolation,
        extractContract(allocator, source, entry_path, .{
            .strict = false,
            .read_file = file_io.readFileForModuleGraph,
        }),
    );

    try file_io.writeFile(
        allocator,
        dependency_path,
        "export function request() { let response = fetchSync('http://localhost:1'); return response; }",
    );
    var non_strict_contract = try extractContract(allocator, source, entry_path, .{
        .strict = false,
        .read_file = file_io.readFileForModuleGraph,
    });
    non_strict_contract.deinit(allocator);
    try testing.expectError(
        error.SoundModeViolation,
        extractContract(allocator, source, entry_path, .{
            .strict = true,
            .read_file = file_io.readFileForModuleGraph,
        }),
    );
}

test "extractContract resolves a file imported only for exported types" {
    const allocator = testing.allocator;
    const file_io = @import("zts-engine").file_io;
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];
    const types_path = try allocator.print("{s}/types.ts", .{dir});
    defer allocator.free(types_path);
    try file_io.writeFile(allocator, types_path,
        \\import type { Nominal } from "zttp:core";
        \\export declare const idBrand: unique symbol;
        \\export type Id = Nominal<string, typeof idBrand>;
        \\export type Chain<T> = { value: T; next: Chain<T> | null };
        \\
    );
    const entry_path = try allocator.print("{s}/entry.ts", .{dir});
    defer allocator.free(entry_path);
    const source =
        \\import type { Chain as List, Id as UserId } /* ; */ from "./types.ts";
        \\import { nominal } from "zttp:core";
        \\function handler(req: Request): Response {
        \\  const id: UserId = nominal<UserId>("u1");
        \\  const list: List<string> = { value: String(id), next: null };
        \\  return Response.text(list.value);
        \\}
    ;

    var contract = try extractContract(allocator, source, entry_path, .{
        .strict = false,
        .read_file = file_io.readFileForModuleGraph,
    });
    defer contract.deinit(allocator);
    try testing.expectEqualStrings(entry_path, contract.handler.path);
    try testing.expectEqual(@as(usize, 0), contract.modules.items.len);
}

test "typed analysis shares one import index through verification" {
    const allocator = testing.allocator;
    const path = "shared-import-index.ts";
    const source =
        \\import { escapeHtml } from "zttp:text";
        \\import { urlEncode } from "zttp:url";
        \\function handler(req: Request): Response {
        \\  return Response.text(urlEncode(escapeHtml(req.method)));
        \\}
    ;
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, path);
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var parsed = ParsedModule.fromAdmittedParser(&frontend.parser, accepted.root, accepted.atoms, path);
    parsed.scopes = &frontend.parser.scopes;
    const handler = handler_function_mod.findHandlerFunction(parsed.ir_view, parsed.root) orelse
        return error.TestUnexpectedResult;

    // Keep the count independent of the test allocator's bucket size.
    var buffer: [256 * 1024]u8 align(64) = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var measured = testing.FailingAllocator.init(fixed.allocator(), .{});
    var session: ModuleAnalysisSession = .{};
    try session.initFull(measured.allocator(), parsed, .{
        .source_types = .{ .direct = path },
        .strict = true,
        .select_verifier = true,
    });
    defer session.deinit();
    try session.complete();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);
    try session.prepareChecked(handler, .{ .module_facts = try session.facts() });
    try testing.expectEqual(@as(u32, 0), try session.runVerifier(handler));
    const checked = session.checkedModule() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), checked.verifierDiagnostics().len);
    try testing.expectEqual(@as(usize, 117_500), measured.allocated_bytes);
}

test "untyped resolution recognizes an imported Result with or without a shared index" {
    const allocator = testing.allocator;
    const source =
        \\import { jwtVerify as verify } from "zttp:auth";
        \\function check() {
        \\  const result = verify("token", "secret", "opts");
        \\  if (result.ok) { return true; }
        \\  return false;
        \\}
    ;
    var parsed_state = try parseSourceForTest(allocator, source);
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var fallback = try resolve(allocator, parsed, .{ .type_env = null, .strict = false });
    defer fallback.deinit();
    var facts = try buildModuleFacts(allocator, parsed, null);
    defer facts.deinit();
    var injected = try resolve(allocator, parsed, .{
        .type_env = null,
        .strict = false,
        .module_facts = &facts,
    });
    defer injected.deinit();

    try testing.expectEqual(@as(usize, 0), injected.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), fallback.boolDiagnostics().len);
}

/// Parse, resolve, check, and extract a contract, releasing everything it
/// allocated. Used by the failure sweep below: the acceptance criterion for
/// reset item 0a is that every compile path, including every failure stage,
/// leaks nothing, and a sweep can only assert that against one function that
/// owns the whole sequence.
fn runCompilePhasesForTest(allocator: std.mem.Allocator, source: []const u8) !void {
    var js_parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer js_parser.deinit();
    const root = try js_parser.parse();

    const view = IrView.fromIRStore(&js_parser.nodes, &js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, root, null);

    const handler_func = handler_function_mod.findHandlerFunction(view, root) orelse
        return error.HandlerNotFound;

    var session: ModuleAnalysisSession = .{};
    try session.initFull(allocator, parsed, .{
        .strict = false,
        .select_verifier = true,
        .select_flow = true,
    });
    defer session.deinit();
    try session.complete();
    try session.prepareChecked(handler_func, .{ .module_facts = try session.facts() });
    _ = try session.runVerifier(handler_func);
    _ = try session.runFlow(handler_func);

    var contract = try session.extractContract("sweep.ts");
    contract.deinit(allocator);
}

test "every compile stage releases what it allocated at any failure index" {
    const allocator = testing.allocator;
    const source =
        \\import { sha256 } from "zttp:crypto";
        \\function make() { return sha256("x"); }
        \\function handler(req) {
        \\  if (req.url === "/a") { return Response.json({ hash: make() }); }
        \\  return Response.text("ok");
        \\}
        \\
    ;
    // The successful run first, both as a control and to learn how many
    // allocations the sweep has to cover.
    var counting = std.testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
    try runCompilePhasesForTest(counting.allocator(), source);
    const total = counting.alloc_index;
    try testing.expect(total > 0);

    // Each iteration fails one allocation. A leak on any unwind path is
    // reported by std.testing.allocator when the test ends, which is the
    // assertion; the error value itself is not interesting.
    var i: usize = 0;
    while (i < total) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = i });
        runCompilePhasesForTest(failing.allocator(), source) catch {};
    }
}

// ---------------------------------------------------------------------------
// The refused-expression type (`t_error`) and its containment
// ---------------------------------------------------------------------------

/// What a probe sees: the phases the real pipeline ran over one TypeScript
/// source. The error type is private to the type checker, so every probe goes
/// through the real phases and reads what the other checkers decided.
const Session = struct {
    allocator: std.mem.Allocator,
    resolved: *ResolvedModule,
    parsed: ParsedModule,
    handler: ?NodeIndex,
};

fn withSession(
    allocator: std.mem.Allocator,
    source: []const u8,
    comptime run: fn (Session) anyerror!void,
) !void {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initInPlace(allocator, allocator, source, "probe.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    const view = IrView.fromIRStore(&frontend.parser.nodes, &frontend.parser.constants);
    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);
    try storage.initWithSource(allocator, .{ .direct = .{
        .module_path = "probe.ts",
        .store = accepted.type_store,
        .ir_view = view,
        .atoms = accepted.atoms,
    } });

    const env = storage.envPtr() orelse return error.TestUnexpectedResult;
    try @import("intrinsic_lowering.zig").validateSource(allocator, &frontend.parser, accepted.atoms, env);
    const lowered_view = IrView.fromIRStore(&frontend.parser.nodes, &frontend.parser.constants);
    const parsed = ParsedModule.fromTypedExisting(lowered_view, accepted.root, accepted.atoms, accepted.type_store);
    var resolved = try resolve(allocator, parsed, .{ .type_env = env, .strict = true });
    defer resolved.deinit();
    try run(.{
        .allocator = allocator,
        .resolved = &resolved,
        .parsed = parsed,
        .handler = handler_function_mod.findHandlerFunction(lowered_view, accepted.root),
    });
}

fn countKind(diagnostics: anytype, kind: anytype) usize {
    var count: usize = 0;
    for (diagnostics) |diagnostic| {
        if (diagnostic.kind == kind) count += 1;
    }
    return count;
}

test "one refused operator gives one type diagnostic" {
    const source =
        \\function handler(req: Request): Response {
        \\  const n: number = 1;
        \\  const m: number = n + "y";
        \\  return Response.text(String(m));
        \\}
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.string_add, diagnostics[0].kind);
            try testing.expectEqual(@as(usize, 1), session.resolved.type_checker.?.refusedExpressionCount());
        }
    }.run);
}

test "a refused value used again gives no second diagnostic" {
    // The refused sum flows into a binding, a call argument, and a ternary.
    // Each must not raise a mismatch of its own on top of ZTS105.
    const source =
        \\function twice(x: number): number {
        \\  return x + x;
        \\}
        \\function handler(req: Request): Response {
        \\  const n: number = 1;
        \\  const m = n + "y";
        \\  const k: number = m;
        \\  const t: number = twice(m);
        \\  const u: number = n === 1 ? m : 2;
        \\  return Response.text(String(k + t + u));
        \\}
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.string_add, diagnostics[0].kind);
        }
    }.run);
}

test "the error type exists only where a type error was reported" {
    // A refused expression implies a reported error. That is the direction a
    // regression breaks: an error type with no diagnostic would be accepted
    // everywhere, silently. The converse holds too: a source with no refused
    // operator never produces the type.
    const RefusingCase = struct {
        source: []const u8,
        expected_refusals: usize,
    };
    const refusing = [_]RefusingCase{
        .{ .source = "function f(n: number): number {\n  const m: number = n + \"y\";\n  return m;\n}", .expected_refusals = 1 },
        .{ .source = "function f(n: number): string {\n  const s = n + \"y\" + \"z\";\n  return s;\n}", .expected_refusals = 2 },
        .{ .source = "function f(n: number): string {\n  const s = n + \"y\";\n  return s.toUpperCase();\n}", .expected_refusals = 1 },
        .{ .source = "function f(n: number): number {\n  return n === 1 ? n + \"y\" : 2;\n}", .expected_refusals = 1 },
        .{ .source = "const n: number = 1;\nfunction f() { if (n + \"y\") { const k = 1; } }", .expected_refusals = 1 },
    };
    const clean = [_][]const u8{
        "function f(n: number): number {\n  const m: number = n + 2;\n  return m;\n}",
        "function f(parts: string[]): string {\n  return parts.join(\"\");\n}",
        "const a: string = \"x\";\nconst b = a === \"x\" ? 1 : 2;",
    };
    // Rule (docs/ts-restrictions.md, ZTS106): `+` accepts only `number + number`,
    // so each `+` with a string operand produces one refused expression and one `string_add` error
    // (`n + "y" + "z"` has two `+` expressions with string right-hand literals).
    inline for (refusing) |case| {
        try withSession(testing.allocator, case.source, struct {
            fn run(session: Session) anyerror!void {
                try testing.expectEqual(case.expected_refusals, session.resolved.type_checker.?.refusedExpressionCount());
                try testing.expectEqual(@as(u32, @intCast(case.expected_refusals)), session.resolved.typeErrorCount());
                const diags = session.resolved.typeDiagnostics();
                try testing.expectEqual(case.expected_refusals, diags.len);
                inline for (0..case.expected_refusals) |idx| {
                    try testing.expectEqual(type_checker_mod.DiagnosticKind.string_add, diags[idx].kind);
                }
            }
        }.run);
    }
    inline for (clean) |source| {
        try withSession(testing.allocator, source, struct {
            fn run(session: Session) anyerror!void {
                try testing.expectEqual(@as(usize, 0), session.resolved.type_checker.?.refusedExpressionCount());
                try testing.expectEqual(@as(u32, 0), session.resolved.typeErrorCount());
            }
        }.run);
    }
}

test "the public inference getter hides the error type and any type built from it" {
    const source =
        \\const n: number = 1;
        \\const joined = n + "y";
        \\const list = [n + "y", "z"];
        \\const pick = n === 1 ? n + "y" : "z";
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const checker = &session.resolved.type_checker.?;
            const view = session.parsed.ir_view;
            var seen: usize = 0;
            var node: NodeIndex = 0;
            while (node < view.nodeCount()) : (node += 1) {
                const tag = view.getTag(node) orelse continue;
                // Every expression kind the sources above build from a refused sum.
                switch (tag) {
                    .binary_op, .array_literal, .ternary => {},
                    else => continue,
                }
                const inferred = checker.inferTypeWithoutDiagnostics(node);
                // Whatever another checker is handed must not mention the error
                // type, however deep: it is unknown to them or a real type.
                try testing.expect(!checker.env.pool.mentionsError(inferred));
                if (tag == .binary_op) {
                    const bin = view.getBinary(node) orelse continue;
                    if (bin.op == .add) {
                        try testing.expectEqual(type_pool_mod.null_type_idx, inferred);
                        seen += 1;
                    }
                }
            }
            try testing.expect(seen >= 3);
        }
    }.run);
}

test "a refused condition is still refused by the boolean checker" {
    // If the error type leaked, `isAssignableTo(error, boolean)` would answer
    // yes and the condition would pass as boolean.
    try withSession(testing.allocator, "const n: number = 1;\nfunction f() { if (n + \"y\") { const k = 1; } }", struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 1), session.resolved.typeDiagnostics().len);
            try testing.expectEqual(
                @as(usize, 1),
                countKind(session.resolved.boolDiagnostics(), bool_checker_mod.DiagnosticKind.condition_not_boolean),
            );
        }
    }.run);
    try withSession(testing.allocator, "const n: number = 1;\nconst q: boolean = !(n + \"y\");", struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(
                @as(usize, 1),
                countKind(session.resolved.boolDiagnostics(), bool_checker_mod.DiagnosticKind.not_operand_not_boolean),
            );
        }
    }.run);
}

test "a refused operand is unknown to the strict checker, not a type it can reason from" {
    // If the error type leaked, `isAssignableTo(null, error)` would answer yes
    // and the strict checker would claim the operand admits null (ZTS624), a
    // statement about a type it was never given.
    try withSession(testing.allocator, "const n: number = 1;\nconst q = (n + \"y\") ?? 0;", struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 1), session.resolved.typeDiagnostics().len);
            try testing.expectEqual(
                @as(usize, 0),
                countKind(session.resolved.strictDiagnostics(), strict_checker_mod.DiagnosticKind.nullish_operator_on_null),
            );
        }
    }.run);
}

fn expectCleanReduce(source: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
            try testing.expectEqual(
                @as(usize, 0),
                countKind(session.resolved.boolDiagnostics(), bool_checker_mod.DiagnosticKind.add_on_non_addable),
            );
            try testing.expectEqual(
                @as(usize, 0),
                countKind(session.resolved.strictDiagnostics(), strict_checker_mod.DiagnosticKind.nullish_operator_on_null),
            );
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "a reduce seed written as dictEmpty with type arguments types the accumulator (spec 16.2)" {
    try expectCleanReduce(
        \\import { dictEmpty, dictGet, dictSet } from "zttp:collections";
        \\function frequencies(words: readonly string[]): Dict<string, number> {
        \\  return words.reduce(
        \\    (counts, word) => dictSet(counts, word, (dictGet(counts, word) ?? 0) + 1),
        \\    dictEmpty<string, number>(),
        \\  );
        \\}
    );
}

test "a reduce seed written as a generic call with a string type argument types the accumulator" {
    try expectCleanReduce(
        \\function empty<T>(): T[] { return []; }
        \\function collect(words: readonly string[]): string[] {
        \\  return words.reduce((acc, word) => [...acc, word], empty<string>());
        \\}
    );
}

const refused_flow_source =
    \\import { env } from "zttp:env";
    \\function handler(req: Request): Response {
    \\  const token = env("API_TOKEN");
    \\  const joined = token + "!";
    \\  const shout = joined.toUpperCase();
    \\  return Response.text(shout);
    \\}
;

test "an error-typed receiver does not make the flow checker or the verifier clean" {
    // `joined` holds a refused sum, so its binding type is the error type and
    // `joined.toUpperCase()` has an error-typed receiver. The flow checker asks
    // the type checker what the receiver is; it must get "unknown", and the
    // secret must still reach the response as a finding. The verifier does not
    // read inferred types, and its verdict is unchanged.
    try withSession(testing.allocator, refused_flow_source, struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 1), session.resolved.typeDiagnostics().len);
            var checked = try CheckedModule.init(session.allocator, session.resolved, .{});
            defer checked.deinit();
            _ = try checked.runVerifier(session.handler.?);
            _ = try checked.runFlow(session.handler.?);
            try testing.expectEqual(
                @as(usize, 1),
                countKind(checked.flowDiagnostics(), flow_checker_mod.DiagnosticKind.secret_in_response),
            );
            try testing.expectEqual(
                @as(usize, 1),
                countKind(checked.verifierDiagnostics(), handler_verifier_mod.DiagnosticKind.unchecked_optional_use),
            );
        }
    }.run);
}

test "a refused payload is a dynamic response schema in the contract, not an inferred one" {
    // The contract builder asks the type checker for the payload's type to
    // derive a response schema. A refused payload must come back unknown, which
    // the builder records as a dynamic response, never as a concrete schema.
    const head = "import { routerMatch } from \"zttp:router\";\n" ++
        "function getX(req: Request): Response {\n  const n: number = 1;\n";
    const tail = "\n  return Response.json(joined);\n}\n" ++
        "const routes = { \"GET /x\": getX };\n" ++
        "function handler(req: Request): Response {\n" ++
        "  const found = routerMatch(routes, req);\n" ++
        "  if (found !== undefined) {\n    return found.handler(req);\n  }\n" ++
        "  return Response.json({ error: \"Not Found\" }, { status: 404 });\n}";
    try withSession(testing.allocator, head ++ "  const joined = n + \"y\";" ++ tail, struct {
        fn run(session: Session) anyerror!void {
            var contract = try extractContractOnlyForTest(session, 1);
            defer contract.deinit(session.allocator);
            try testing.expectEqual(@as(usize, 1), contract.api.routes.items.len);
            const route = contract.api.routes.items[0];
            try testing.expectEqual(@as(usize, 1), route.responses.items.len);
            try testing.expect(route.responses.items[0].schema == .dynamic);
        }
    }.run);
    // The same route with an unrefused payload does infer a schema, so the
    // dynamic answer above comes from the refusal and not from the route shape.
    try withSession(testing.allocator, head ++ "  const joined = n + 2;" ++ tail, struct {
        fn run(session: Session) anyerror!void {
            var contract = try extractContractOnlyForTest(session, 0);
            defer contract.deinit(session.allocator);
            const route = contract.api.routes.items[0];
            try testing.expect(route.responses.items[0].schema == .inline_json);
        }
    }.run);
}

test "a request header read inside a spread operand is a header parameter of the route" {
    // The API scan once dropped spread operands, so this header never reached
    // the contract's API section.
    const source = "import { routerMatch } from \"zttp:router\";\n" ++
        "function getA(req: Request): Response {\n" ++
        "  return Response.json({ ...{ auth: req.headers[\"authorization\"] } });\n}\n" ++
        "const routes = { \"GET /a\": getA };\n" ++
        "function handler(req: Request): Response {\n" ++
        "  const found = routerMatch(routes, req);\n" ++
        "  if (found === undefined) { return Response.text(\"nf\"); }\n" ++
        "  return found.handler(req);\n}";
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            var contract = try extractContractOnlyForTest(session, 0);
            defer contract.deinit(session.allocator);
            try testing.expectEqual(@as(usize, 1), contract.api.routes.items.len);
            const route = contract.api.routes.items[0];
            try testing.expectEqual(@as(usize, 1), route.header_params.items.len);
            try testing.expectEqualStrings("authorization", route.header_params.items[0].name);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// One message per node when `check` reports every computed stage
// ---------------------------------------------------------------------------

test "dropRepeatsOfTypeErrors removes a boolean diagnostic on the node a type error names" {
    try withSession(testing.allocator, "const n: number = 1;\nfunction f() { if (n + \"y\") { const k = 1; } }", struct {
        fn run(session: Session) anyerror!void {
            const resolved = session.resolved;
            // Both stages report the same expression before the drop.
            try testing.expectEqual(@as(usize, 1), resolved.typeDiagnostics().len);
            try testing.expectEqual(@as(u32, 1), resolved.bool_error_count);
            resolved.dropRepeatsOfTypeErrors();
            try testing.expectEqual(@as(usize, 1), resolved.typeDiagnostics().len);
            try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
            try testing.expectEqual(@as(u32, 0), resolved.bool_error_count);
        }
    }.run);
}

test "dropRepeatsOfTypeErrors keeps a boolean diagnostic on a different node" {
    const source =
        \\const n: number = 1;
        \\const m: number = n + "y";
        \\function f() { if (5) { const k = 1; } }
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const resolved = session.resolved;
            resolved.dropRepeatsOfTypeErrors();
            try testing.expectEqual(@as(usize, 1), resolved.typeDiagnostics().len);
            try testing.expectEqual(@as(u32, 1), resolved.bool_error_count);
        }
    }.run);
}

test "dropRepeatsOfTypeErrors removes a strict diagnostic below a type error and keeps one beside it" {
    // The first call has too many arguments (a type error on the call node), and
    // its second argument is a partly annotated arrow (ZTS601 below that node).
    // The second statement holds the same arrow outside any type error.
    const source =
        \\function one(a: number): number {
        \\  return a;
        \\}
        \\function handler(req: Request): Response {
        \\  const x: number = one(1, (a: number, b) => a);
        \\  const y = [1].map((a: number, b) => a);
        \\  return Response.text(String(x));
        \\}
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const resolved = session.resolved;
            // Rule (docs/typescript.md, ZTS202): `one` takes 1 argument, called with 2.
            try testing.expectEqual(@as(u32, 1), resolved.typeErrorCount());
            const type_diags = resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), type_diags.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.arg_count_mismatch, type_diags[0].kind);
            const before = countKind(resolved.strictDiagnostics(), strict_checker_mod.DiagnosticKind.missing_public_annotation);
            resolved.dropRepeatsOfTypeErrors();
            const after = countKind(resolved.strictDiagnostics(), strict_checker_mod.DiagnosticKind.missing_public_annotation);
            // One diagnostic below the call node and one in the second statement.
            try testing.expectEqual(@as(usize, 2), before);
            try testing.expectEqual(@as(usize, 1), after);
        }
    }.run);
}

test "dropRepeatsOfTypeErrors does nothing without a type error" {
    try withSession(testing.allocator, "const n: number = 1;\nfunction f() { if (5) { const k = 1; } }", struct {
        fn run(session: Session) anyerror!void {
            const resolved = session.resolved;
            resolved.dropRepeatsOfTypeErrors();
            try testing.expectEqual(@as(u32, 1), resolved.bool_error_count);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// Boolean-context operands typed under the guards of `&&` and `||`
// ---------------------------------------------------------------------------

/// The boolean checker's error count over one source that passes the type
/// checker, read through the real phases.
fn expectBoolErrors(source: []const u8, comptime expected: u32) !void {
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(expected, session.resolved.bool_error_count);
        }
    }.run);
}

const guard_union_decl = "type Ev = { kind: \"a\"; flag: boolean } | { kind: \"b\"; n: number };\n";

test "the right operand of && is typed under the left operand's guard" {
    // An optional boolean read after an undefined test.
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v !== undefined && v; }",
        0,
    );
    // A discriminant test selects the member that has the field.
    try expectBoolErrors(
        guard_union_decl ++ "function f(e: Ev): boolean { return e.kind === \"a\" && e.flag; }",
        0,
    );
    // A chain of tests: each guard reaches every operand to its right.
    try expectBoolErrors(
        "function f(a: boolean | undefined, b: boolean | undefined): boolean {" ++
            " return a !== undefined && b !== undefined && a && b; }",
        0,
    );
    // A condition that is itself a conjunction, in `if` and in a ternary.
    try expectBoolErrors(
        "function f(v: boolean | undefined): number { if (v !== undefined && v) { return 1; } return 0; }",
        0,
    );
    try expectBoolErrors(
        "function f(v: boolean | undefined): number { return v !== undefined && v ? 1 : 0; }",
        0,
    );
}

test "the right operand of || is typed under the negated left guard" {
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v === undefined || !v; }",
        0,
    );
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v === undefined || v; }",
        0,
    );
    // The disjunction of two tests is false only when both failed.
    try expectBoolErrors(
        "function f(a: boolean | undefined, b: boolean | undefined): boolean {" ++
            " return a === undefined || b === undefined || a || b; }",
        0,
    );
}

test "a guard does not reach an operand the left side does not decide" {
    // `||` runs its right side when the left one was false, so a test that
    // narrows the true branch narrows nothing there.
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v !== undefined || v; }",
        1,
    );
    // `&&` runs its right side when the left one was true.
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v === undefined && v; }",
        1,
    );
    // The false side of a conjunction decides neither of its operands.
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return (v !== undefined && v) || v; }",
        1,
    );
    // An operand with no guard keeps its declared type.
    try expectBoolErrors(
        "function f(v: boolean | undefined): boolean { return v && true; }",
        1,
    );
}

test "a guard of && ends with the expression it guards" {
    try expectBoolErrors(
        "function f(v: boolean | undefined): number {\n" ++
            "  const both = v !== undefined && v;\n" ++
            "  return v ? 1 : 0;\n" ++
            "}",
        1,
    );
}

test "the walk records a boolean-context operand's type inside a function declaration" {
    // The boolean checker does not walk a `function` declaration body, so a
    // corpus case cannot see these types yet. The type checker does walk it,
    // and the recorded types are what the boolean checker will read.
    const source =
        \\function f(v: boolean | undefined): boolean {
        \\  return v !== undefined && v;
        \\}
        \\function g(v: boolean | undefined): boolean {
        \\  return v === undefined || !v;
        \\}
    ;
    try withSession(testing.allocator, source, struct {
        fn run(session: Session) anyerror!void {
            const checker = &session.resolved.type_checker.?;
            const view = session.parsed.ir_view;
            var operands: usize = 0;
            var idx: NodeIndex = 0;
            while (idx < view.nodeCount()) : (idx += 1) {
                if (view.getTag(idx) != .binary_op) continue;
                const bin = view.getBinary(idx) orelse continue;
                if (bin.op != .and_op and bin.op != .or_op) continue;
                for ([_]NodeIndex{ bin.left, bin.right }) |operand| {
                    const recorded = checker.contextTypeOf(operand) orelse return error.OperandNotRecorded;
                    try testing.expect(checker.env.isAssignableTo(recorded, checker.env.pool.idx_boolean));
                    operands += 1;
                }
            }
            try testing.expectEqual(@as(usize, 4), operands);
        }
    }.run);
}

// ---------------------------------------------------------------------------
// Boolean-context false positives: intrinsic guards, nested members, typeof
// over unknown, and for-of element variables
// ---------------------------------------------------------------------------

/// Fail unless the type checker recorded a boolean type for each of the
/// `expected` boolean-context operands of `source`: the conditions of `if` and
/// ternary, and the operands of `!`, `&&` and `||`. The boolean checker walks
/// only arrows and module code today, so a `function` declaration is read here
/// through the types the type checker recorded, which are the ones the boolean
/// checker will read once it walks those bodies.
fn expectEveryContextBoolean(source: []const u8, comptime expected: usize) !void {
    const Probe = struct {
        fn operand(checker: *type_checker_mod.TypeChecker, node: NodeIndex) !void {
            const recorded = checker.contextTypeOf(node) orelse return error.OperandNotRecorded;
            try testing.expect(checker.env.isAssignableTo(recorded, checker.env.pool.idx_boolean));
        }
        fn run(session: Session) anyerror!void {
            const checker = &session.resolved.type_checker.?;
            const view = session.parsed.ir_view;
            var seen: usize = 0;
            var idx: NodeIndex = 0;
            while (idx < view.nodeCount()) : (idx += 1) {
                switch (view.getTag(idx) orelse continue) {
                    .if_stmt => {
                        try operand(checker, (view.getIfStmt(idx) orelse continue).condition);
                        seen += 1;
                    },
                    .ternary => {
                        try operand(checker, (view.getTernary(idx) orelse continue).condition);
                        seen += 1;
                    },
                    .unary_op => {
                        const un = view.getUnary(idx) orelse continue;
                        if (un.op != .not) continue;
                        try operand(checker, un.operand);
                        seen += 1;
                    },
                    .binary_op => {
                        const bin = view.getBinary(idx) orelse continue;
                        if (bin.op != .and_op and bin.op != .or_op) continue;
                        try operand(checker, bin.left);
                        try operand(checker, bin.right);
                        seen += 2;
                    },
                    // exhaustive: test probe: node kinds without a condition operand are not counted, and the test compares the count to an expected value.
                    else => {},
                }
            }
            try testing.expectEqual(expected, seen);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "isDict and isBytes are booleans in every boolean context" {
    try expectBoolErrors(
        "function f(d: unknown): number { if (isDict(d)) { return 1; } return 0; }",
        0,
    );
    try expectBoolErrors(
        "function f(d: unknown): boolean { return !isDict(d) || (isBytes(d) && true); }",
        0,
    );
    try expectBoolErrors(
        "function f(d: unknown): number { return isBytes(d) ? 1 : 0; }",
        0,
    );
    // Control: an unknown value itself is still not a boolean.
    try expectBoolErrors(
        "function f(d: unknown): number { if (d) { return 1; } return 0; }",
        1,
    );
    try expectEveryContextBoolean(
        \\function classify(doc: unknown): number {
        \\  if (isDict(doc)) { return 1; }
        \\  return !isBytes(doc) ? 2 : 3;
        \\}
    , 3);
}

test "a member read through a record parameter's named field is typed" {
    const todo = "type Todo = { text: string; done: boolean };\n";
    try expectBoolErrors(
        todo ++ "function f(p: { todo: Todo }): number { return p.todo.done ? 1 : 0; }",
        0,
    );
    try expectBoolErrors(
        todo ++ "function f(p: { todo: Todo }): boolean { return !p.todo.done && p.todo.done; }",
        0,
    );
    // Control: the field read resolves to its declared type, which is a string.
    try expectBoolErrors(
        todo ++ "function f(p: { todo: Todo }): number { return p.todo.text ? 1 : 0; }",
        1,
    );
    try expectEveryContextBoolean(todo ++
        \\function progress(props: { todo: Todo }): number {
        \\  return props.todo.done ? 1 : 0;
        \\}
    , 1);
}

test "typeof over an unknown value refines it to the named primitive" {
    try expectBoolErrors(
        "function f(v: unknown): number { if (typeof v === \"boolean\") { if (v) { return 1; } } return 0; }",
        0,
    );
    // The negated form refines the other branch.
    try expectBoolErrors(
        "function f(v: unknown): number { if (typeof v !== \"boolean\") { return 0; } return v ? 1 : 0; }",
        0,
    );
    // Control: a refinement to a string is not a boolean.
    try expectBoolErrors(
        "function f(v: unknown): number { if (typeof v === \"string\") { if (v) { return 1; } } return 0; }",
        1,
    );
    // Control: the refinement ends with the branch.
    try expectBoolErrors(
        "function f(v: unknown): number { if (typeof v === \"boolean\") { return 1; } return v ? 1 : 0; }",
        1,
    );
    try expectEveryContextBoolean(
        \\function flagOf(v: unknown): number {
        \\  if (typeof v === "boolean") {
        \\    if (v) { return 1; }
        \\  }
        \\  return 0;
        \\}
    , 2);
}

test "the element variable of for-of over an array takes the element type" {
    try expectBoolErrors(
        "function f(flags: boolean[]): number { for (const flag of flags) { if (flag) { return 1; } } return 0; }",
        0,
    );
    // Control: a string element is not a boolean.
    try expectBoolErrors(
        "function f(names: string[]): number { for (const name of names) { if (name) { return 1; } } return 0; }",
        1,
    );
    try expectEveryContextBoolean(
        \\function firstSet(flags: boolean[]): number {
        \\  for (const flag of flags) {
        \\    if (flag) { return 1; }
        \\  }
        \\  return 0;
        \\}
    , 1);
}

// ---------------------------------------------------------------------------
// Declared parameter types in the boolean checker's diagnostics
// ---------------------------------------------------------------------------

/// Whether the boolean checker reported a diagnostic of `kind` over one source.
fn expectBoolKind(source: []const u8, comptime kind: bool_checker_mod.DiagnosticKind, comptime expected: bool) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            var seen = false;
            for (session.resolved.boolDiagnostics()) |diagnostic| {
                if (diagnostic.kind == kind) seen = true;
            }
            try testing.expectEqual(expected, seen);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "arithmetic on a parameter declared string is refused" {
    try expectBoolKind(
        "function f(s: string): number { return s - 1; }",
        .arithmetic_on_non_numeric,
        true,
    );
    try expectBoolKind(
        "function f(b: boolean): number { return b * 2; }",
        .arithmetic_on_non_numeric,
        true,
    );
    try expectBoolKind(
        "function f(xs: number[]): number { return 2 / xs; }",
        .arithmetic_on_non_numeric,
        true,
    );
    // An optional string is not a number either.
    try expectBoolKind(
        "function f(s: string | undefined): number { return s - 1; }",
        .arithmetic_on_non_numeric,
        true,
    );
    // A union of string literals is a string.
    try expectBoolKind(
        "function f(m: \"GET\" | \"POST\"): number { return m - 1; }",
        .arithmetic_on_non_numeric,
        true,
    );
}

test "arithmetic on a parameter declared number is accepted" {
    try expectBoolKind(
        "function f(n: number, m: number): number { return n - m * 2; }",
        .arithmetic_on_non_numeric,
        false,
    );
}

/// How many ZTS104 and ZTS106 diagnostics the boolean checker reported over one source.
fn expectArithCounts(source: []const u8, comptime arith: usize, comptime addable: usize) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(arith, countKind(diagnostics, bool_checker_mod.DiagnosticKind.arithmetic_on_non_numeric));
            try testing.expectEqual(addable, countKind(diagnostics, bool_checker_mod.DiagnosticKind.add_on_non_addable));
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "plus on a parameter declared number or undefined is refused" {
    try expectArithCounts(
        "function inc(x: number | undefined): number { return x + 1; }",
        0,
        1,
    );
}

test "times on a result that may be undefined is refused" {
    try expectArithCounts(
        \\function pick(flag: boolean): number | undefined { return flag ? 3 : undefined; }
        \\const x = pick(false);
        \\const total = x * 2;
    ,
        1,
        0,
    );
}

test "minus on an optional field is refused" {
    try expectArithCounts(
        \\type Box = { n?: number };
        \\const b: Box = {};
        \\const total = b.n - 1;
    ,
        1,
        0,
    );
}

test "unary minus on a value that may be undefined is refused" {
    try expectArithCounts(
        "function neg(x: number | undefined): number { return -x; }",
        1,
        0,
    );
}

test "plus on an array index read is refused" {
    try expectArithCounts(
        \\const xs: number[] = [1, 2];
        \\const total = xs[5] + 1;
    ,
        0,
        1,
    );
}

test "times on a parameter declared unknown is refused" {
    try expectArithCounts(
        "function twice(v: unknown): number { return v * 2; }",
        1,
        0,
    );
}

test "plus on a parameter declared number or null is refused" {
    try expectArithCounts(
        "function inc(x: number | null): number { return x + 1; }",
        0,
        1,
    );
}

test "a refused plus does not refuse the times around it" {
    try expectArithCounts(
        "function f(x: number | undefined): number { return (x + 1) * 2; }",
        0,
        1,
    );
}

test "minus on a type parameter is refused" {
    try expectArithCounts(
        "function f<T>(v: T): number { return v - 1; }",
        1,
        0,
    );
}

test "unary minus on a boolean is refused" {
    try expectArithCounts(
        "function neg(b: boolean): number { return -b; }",
        1,
        0,
    );
}

test "a plus on an optional string leaves the times around it alone" {
    try expectArithCounts(
        \\type Box = { s?: string };
        \\const b: Box = {};
        \\const total = (b.s + 1) * 2;
    ,
        0,
        1,
    );
}

test "the refusal of an optional number names the type and the guard to write" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqualStrings("'number | undefined' operand in '*' operator; arithmetic requires numbers", diagnostics[0].message);
            try testing.expectEqualStrings(
                "compare with undefined in an if and compute inside the branch, or supply a default with ??",
                diagnostics[0].help orelse "",
            );
        }
    };
    try withSession(testing.allocator, "function f(x: number | undefined): number { return x * 2; }", Probe.run);
}

test "the refusal of a nullable number gives the null help text" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqualStrings(
                "compare with null in an if, and compute inside the branch",
                diagnostics[0].help orelse "",
            );
        }
    };
    try withSession(testing.allocator, "function f(x: number | null): number { return x * 2; }", Probe.run);
}

test "the refusal of a number that may be null or undefined gives the nested if help text" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqualStrings(
                "compare with undefined and with null in nested ifs, and compute inside the inner branch",
                diagnostics[0].help orelse "",
            );
        }
    };
    try withSession(testing.allocator, "function f(x: number | null | undefined): number { return x * 2; }", Probe.run);
}

test "the refusal of an unknown operand gives the typeof help text" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqualStrings("'unknown' operand in '*' operator; arithmetic requires numbers", diagnostics[0].message);
            try testing.expectEqualStrings(
                "narrow the value to number first, for example with typeof in an if",
                diagnostics[0].help orelse "",
            );
        }
    };
    try withSession(testing.allocator, "function f(v: unknown): number { return v * 2; }", Probe.run);
}

test "a plus on an optional number reports the addition message" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.boolDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqualStrings("'number | undefined' operand in '+' operator; addition requires numbers", diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, "function f(x: number | undefined): number { return x + 1; }", Probe.run);
}

test "arithmetic on a value proven to be a number is accepted" {
    try expectArithCounts(
        "function f(x: number | undefined): number { if (x !== undefined) { return x + 1; } return 0; }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(x: number | undefined): number { return x !== undefined ? x + 1 : 0; }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(x: number | undefined): boolean { return x !== undefined && x * 2 > 1; }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(xs: number[]): number[] { return xs.map((v: number): number => v * 2); }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(x: number | undefined): number { if (x === undefined) { return 0; } return x + 1; }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(x: number | undefined): number { return (x ?? 0) + 1; }",
        0,
        0,
    );
    try expectArithCounts(
        "function f(v: unknown): number { if (typeof v === \"number\") { return v * 2; } return 0; }",
        0,
        0,
    );
    try expectArithCounts(
        \\function f(xs: number[]): number {
        \\  let total = 0;
        \\  for (const v of xs) { total = total + v * 2; }
        \\  return total;
        \\}
    ,
        0,
        0,
    );
    try expectArithCounts(
        \\import { match } from "zttp:core";
        \\type Msg = { kind: "n"; value: number } | { kind: "s"; text: string };
        \\function f(m: Msg): number {
        \\  return match(m).with({ kind: "n" }, (selected) => selected.value + 1).otherwise(() => 0);
        \\}
    ,
        0,
        0,
    );
    try expectArithCounts(
        "function f(xs: number[]): number { return xs.length - 1; }",
        0,
        0,
    );
}

test "plus on a parameter declared boolean or object is refused" {
    try expectBoolKind(
        "function f(b: boolean): number { return b + 1; }",
        .add_on_non_addable,
        true,
    );
    try expectBoolKind(
        "function f(xs: number[]): number { return 1 + xs; }",
        .add_on_non_addable,
        true,
    );
    try expectBoolKind(
        "function f(a: number, b: number): number { return a + b; }",
        .add_on_non_addable,
        false,
    );
}

test "a fallback on a parameter that cannot be undefined is reported" {
    try expectBoolKind(
        "function f(s: string): string { return s ?? \"x\"; }",
        .nullish_on_non_nullable,
        true,
    );
    try expectBoolKind(
        "function f(s: string | undefined): string { return s ?? \"x\"; }",
        .nullish_on_non_nullable,
        false,
    );
    try expectBoolKind(
        "function f(n: number | undefined): number { return n ?? 1; }",
        .nullish_on_non_nullable,
        false,
    );
}

test "a comparison with undefined or typeof on a parameter with a known type is reported" {
    try expectBoolKind(
        "function f(s: string): boolean { return s === undefined; }",
        .tautological_comparison,
        true,
    );
    try expectBoolKind(
        "function f(s: string): boolean { return typeof s === \"string\"; }",
        .tautological_comparison,
        true,
    );
    try expectBoolKind(
        "function f(s: string | undefined): boolean { return s === undefined; }",
        .tautological_comparison,
        false,
    );
    try expectBoolKind(
        "function f(v: unknown): boolean { return typeof v === \"string\"; }",
        .tautological_comparison,
        false,
    );
}

fn extractSoundSessionForTest(
    allocator: std.mem.Allocator,
    parsed: ParsedModule,
    options: ExtractContractOptions,
) !HandlerContract {
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initSoundExtraction(allocator, parsed, options);
    defer analysis.deinit();
    try analysis.complete();
    return analysis.extractContract("existing-checker.ts");
}

fn extractContractOnlyForTest(session: Session, expected_refused_count: usize) !HandlerContract {
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(session.allocator, session.parsed, .{ .extraction = .{ .strict = false } });
    defer analysis.deinit();
    try analysis.complete();
    try testing.expectEqual(expected_refused_count, analysis.contract_checker.?.refusedExpressionCount());
    return analysis.extractContract("probe.ts");
}

fn expectExistingCheckerFacts(contract: *const HandlerContract, authored: bool) !void {
    try testing.expectEqual(@as(usize, 1), contract.holes.items.len);
    try testing.expectEqualStrings(
        if (authored) "string" else "unknown",
        contract.holes.items[0].expected_type,
    );
    var saw_proof = false;
    for (contract.function_capsules.items) |capsule| {
        if (!std.mem.eql(u8, capsule.function, "proved")) continue;
        try testing.expectEqual(if (authored) @as(usize, 1) else 0, capsule.declared.items.len);
        if (authored) try testing.expectEqualStrings("deterministic", capsule.declared.items[0]);
        saw_proof = true;
    }
    try testing.expect(saw_proof);
    var saw_effect = false;
    for (contract.function_effect_capsules.items) |capsule| {
        if (!std.mem.eql(u8, capsule.function, "effectful")) continue;
        try testing.expectEqual(if (authored) @as(usize, 1) else 0, capsule.declared.items.len);
        if (authored) {
            try testing.expectEqualStrings("crypto", capsule.declared.items[0]);
            try testing.expectEqual(@as(usize, 1), capsule.inferred.items.len);
            try testing.expectEqualStrings("crypto", capsule.inferred.items[0]);
        }
        saw_effect = true;
    }
    try testing.expect(saw_effect);
}

test "sound extraction sessions preserve source selection and direct ownership" {
    const allocator = testing.allocator;
    const source =
        \\import { sha256 } from "zttp:crypto";
        \\function proved(value: string): Proof<string, "deterministic"> { return value; }
        \\function effectful(value: string): Effects<string, "crypto"> { return sha256(value); }
        \\function incomplete(): string { return hole(); }
        \\function handler(req: Request): Response {
        \\  return Response.text(effectful(proved(incomplete())));
        \\}
        \\
    ;
    var direct_atoms = AtomTable.init(allocator);
    defer direct_atoms.deinit();
    var direct_parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer direct_parser.deinit();
    direct_parser.setAtomTable(&direct_atoms);
    const direct_root = try direct_parser.parse();
    const direct_view = IrView.fromIRStore(&direct_parser.nodes, &direct_parser.constants);
    const direct_parsed = ParsedModule.fromTypedExisting(
        direct_view,
        direct_root,
        &direct_atoms,
        &direct_parser.type_store,
    );
    const direct_unbound = ParsedModule.fromExisting(direct_view, direct_root, &direct_atoms);
    var omitted = try extractSoundSessionForTest(allocator, direct_parsed, .{ .source_types = .omitted, .strict = false });
    defer omitted.deinit(allocator);
    try expectExistingCheckerFacts(&omitted, false);

    var direct = try extractSoundSessionForTest(allocator, direct_parsed, .{ .source_types = .{ .direct = "source-selection-test.ts" }, .strict = false });
    defer direct.deinit(allocator);
    try expectExistingCheckerFacts(&direct, true);

    try testing.expectError(
        error.DirectTypeSyntaxUnavailable,
        extractSoundSessionForTest(allocator, direct_unbound, .{ .source_types = .{ .direct = "source-selection-test.ts" }, .strict = false }),
    );
}

threadlocal var source_selection_graph_reads: usize = 0;

const sourceSelectionGraphEntry =
    \\import { helper } from "./dep.ts";
    \\function handler(req: Request): Proof<Response, "pure"> { return Response.text(helper()); }
;

fn readSourceSelectionGraphFile(
    allocator: std.mem.Allocator,
    path: []const u8,
) modules_mod.module_graph.ReadFileError![]const u8 {
    source_selection_graph_reads += 1;
    if (!std.mem.endsWith(u8, path, "dep.ts")) return error.FileNotFound;
    return allocator.dupe(u8,
        \\export function helper(): Proof<string, "deterministic"> { return "ok"; }
    );
}

test "contract-only graph sessions omit every supplied source selection" {
    const allocator = testing.allocator;
    const entry_path = "/source-selection/entry.ts";
    var graph = modules_mod.ModuleGraph.init(allocator);
    defer graph.deinit();
    try graph.build(entry_path, sourceSelectionGraphEntry, readSourceSelectionGraphFile);
    try testing.expectEqual(@as(usize, 2), graph.module_list.items.len);
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var strings = string_mod.StringTable.init(allocator);
    defer strings.deinit();
    var compiler = modules_mod.ModuleCompiler.init(allocator, &atoms, &strings);
    var compiled = try compiler.compileAll(&graph);
    defer compiled.deinit();
    defer for (compiled.codegens) |*codegen| codegen.freeOwnedConstantPayloads();
    try testing.expectEqual(@as(usize, 2), compiled.modules.len);

    const modes = [_]ModuleSourceTypeInput{ .omitted, .{ .direct = "/source-selection/entry.ts" } };
    try testing.expectEqual(@as(usize, 2), modes.len);
    var baseline: [2]?[]u8 = @splat(null);
    defer for (baseline) |bytes| if (bytes) |owned| allocator.free(owned);
    var merged_baseline: ?[]u8 = null;
    defer if (merged_baseline) |owned| allocator.free(owned);
    var observations: usize = 0;
    for (modes) |mode| {
        var merged = try handler_contract_mod.initMergedContract(allocator, entry_path);
        defer merged.deinit(allocator);
        for (compiled.modules, compiled.parsers, 0..) |module, *parser, index| {
            const graph_module = &graph.module_list.items[graph.execution_order[index]];
            const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
            const parsed = ParsedModule.fromTypedExisting(view, module.root, &atoms, &parser.type_store);
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initContractOnly(allocator, parsed, .{ .extraction = .{
                .source_types = mode,
                .strict = false,
            } });
            defer analysis.deinit();
            try analysis.complete();
            try testing.expectEqual(type_env_mod.SourceTypeMode.omitted, analysis.type_env_storage.envPtr().?.sourceTypeMode().?);
            var contract = try analysis.extractContract(graph_module.path);
            defer contract.deinit(allocator);
            const is_entry = index == compiled.modules.len - 1;
            const capsule_count: usize = if (is_entry) 0 else 1;
            try testing.expectEqual(capsule_count, contract.function_capsules.items.len);
            try testing.expectEqual(capsule_count, contract.function_effect_capsules.items.len);
            for (contract.function_capsules.items) |capsule| {
                try testing.expectEqualStrings("helper", capsule.function);
                try testing.expectEqual(@as(usize, 0), capsule.declared.items.len);
            }
            for (contract.function_effect_capsules.items) |capsule| {
                try testing.expectEqualStrings("helper", capsule.function);
                try testing.expectEqual(@as(usize, 0), capsule.declared.items.len);
            }
            try testing.expect(contract.declared_specs_implicit);
            const defaults = @import("spec_discharge.zig").default_spec_names;
            try testing.expect(defaults.len > 1);
            try testing.expectEqual(defaults.len, contract.declared_specs.items.len);
            for (defaults) |expected| {
                var matches: usize = 0;
                for (contract.declared_specs.items) |actual| {
                    if (std.mem.eql(u8, expected, actual)) matches += 1;
                }
                try testing.expectEqual(@as(usize, 1), matches);
            }
            const json = try serializeContractForTest(allocator, &contract);
            defer allocator.free(json);
            if (baseline[index]) |expected| {
                try testing.expectEqualStrings(expected, json);
            } else {
                baseline[index] = try allocator.dupe(u8, json);
            }
            try handler_contract_mod.mergeModuleContract(allocator, &merged, &contract, index == compiled.modules.len - 1);
            observations += 1;
        }
        try testing.expect(merged.properties == null);
        const merged_json = try serializeContractForTest(allocator, &merged);
        defer allocator.free(merged_json);
        if (merged_baseline) |expected| {
            try testing.expectEqualStrings(expected, merged_json);
        } else {
            merged_baseline = try allocator.dupe(u8, merged_json);
        }
    }
    try testing.expectEqual(@as(usize, 4), observations);
}

test "source graph uses compiled direct entry types and omits dependency types" {
    const allocator = testing.allocator;
    const Probe = struct {
        var entries: usize = 0;
        var dependencies: usize = 0;

        fn scan(view: IrView) anyerror!void {
            for (0..view.nodeCount()) |index| {
                const node: NodeIndex = @intCast(index);
                if (view.getTag(node) != .import_decl) continue;
                entries += 1;
                return;
            }
            dependencies += 1;
        }
    };
    const selections = [_]?ModuleSourceTypeInput{ .{ .direct = "/source-selection/entry.ts" }, null };
    for (selections) |selection| {
        Probe.entries = 0;
        Probe.dependencies = 0;
        source_selection_graph_reads = 0;
        var direct = try extractContract(allocator, sourceSelectionGraphEntry, "/source-selection/entry.ts", .{
            .source_types = selection,
            .read_file = readSourceSelectionGraphFile,
            .module_scan = Probe.scan,
            .strict = false,
        });
        defer direct.deinit(allocator);
        try testing.expectEqual(@as(usize, 1), source_selection_graph_reads);
        try testing.expectEqual(@as(usize, 1), Probe.entries);
        try testing.expectEqual(@as(usize, 1), Probe.dependencies);
        try testing.expect(direct.properties == null);
    }
}

fn expectOmittedHelperReceipt(
    contract: *const HandlerContract,
    function_name: []const u8,
    expected_type: []const u8,
    expected_json_len: usize,
    expected_json_sha256: []const u8,
) !void {
    try testing.expectEqual(@as(usize, 1), contract.function_capsules.items.len);
    const proof = contract.function_capsules.items[0];
    try testing.expectEqualStrings(function_name, proof.function);
    try testing.expectEqual(@as(u32, 1), proof.line);
    try testing.expectEqual(@as(usize, 0), proof.declared.items.len);
    try testing.expect(proof.proven_total);
    try testing.expect(proof.proven_pure);
    try testing.expect(proof.proven_read_only);
    try testing.expect(proof.proven_deterministic);
    try testing.expect(!proof.discharged);
    try testing.expect(!proof.exported);
    try testing.expect(proof.handler_reachable);

    try testing.expectEqual(@as(usize, 1), contract.function_effect_capsules.items.len);
    const effect = contract.function_effect_capsules.items[0];
    try testing.expectEqualStrings(function_name, effect.function);
    try testing.expectEqual(@as(u32, 1), effect.line);
    try testing.expectEqual(@as(usize, 0), effect.declared.items.len);
    try testing.expectEqual(@as(usize, 0), effect.inferred.items.len);
    try testing.expect(!effect.discharged);
    try testing.expect(!effect.exported);
    try testing.expect(effect.handler_reachable);

    try testing.expectEqual(@as(usize, 1), contract.holes.items.len);
    const hole = contract.holes.items[0];
    try testing.expectEqualStrings(function_name, hole.function);
    try testing.expectEqual(@as(u32, 1), hole.line);
    try testing.expectEqual(@as(u32, 36), hole.column);
    try testing.expectEqualStrings(expected_type, hole.expected_type);
    try testing.expectEqual(@as(usize, 0), hole.remaining_budget.items.len);
    try testing.expect(!hole.budget_declared);
    try testing.expectEqual(@as(usize, 0), hole.undischarged.items.len);
    try testing.expectEqual(@as(usize, 0), hole.in_scope.items.len);
    try testing.expectEqual(@as(usize, 1), contract.spec_diagnostics.items.len);

    const json = try serializeContractForTest(testing.allocator, contract);
    defer testing.allocator.free(json);
    try testing.expectEqual(expected_json_len, json.len);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(json);
    const actual_hash = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    try testing.expectEqualStrings(expected_json_sha256, &actual_hash);
}

fn extractOmittedContractForTest(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
) !HandlerContract {
    var source_owner: source_frontend_mod.DirectCheckSource = undefined;
    try source_owner.initInPlace(allocator, allocator, source, filename);
    defer source_owner.deinit();
    const accepted = source_owner.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromTypedExisting(accepted.ir_view, accepted.root, accepted.atoms, accepted.type_store),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();
    try testing.expectEqual(
        type_env_mod.SourceTypeMode.omitted,
        analysis.type_env_storage.envPtr().?.sourceTypeMode().?,
    );
    return analysis.extractContract(filename);
}

test "explicit omitted selection preserves native ABI holes and hides authored signatures" {
    const allocator = testing.allocator;
    const abi_source =
        \\function isDict(): number { return hole(); }
        \\function handler(req: Request): Response { return Response.text(String(isDict(undefined))); }
    ;
    var abi_contract = try extractOmittedContractForTest(
        allocator,
        abi_source,
        "omitted-abi-is-dict.ts",
    );
    defer abi_contract.deinit(allocator);
    try expectOmittedHelperReceipt(
        &abi_contract,
        "isDict",
        "boolean",
        3304,
        "5bcfc001cca919c90b0b63507bfc78a69d2e32d3deb0f9895abde0fd6cb42d61",
    );

    const helper_source =
        \\function helper(): number { return hole(); }
        \\function handler(req: Request): Response { return Response.text(String(helper())); }
    ;
    var helper_contract = try extractOmittedContractForTest(
        allocator,
        helper_source,
        "omitted-ordinary-helper.ts",
    );
    defer helper_contract.deinit(allocator);
    try expectOmittedHelperReceipt(
        &helper_contract,
        "helper",
        "unknown",
        3308,
        "21151ecfda9a7a9a38d7b366ac38dc3090843ba723cc9b8b7056a78f96e8a416",
    );
}

test "an empty parser-owned Store selects direct and remains distinct from omitted" {
    const allocator = testing.allocator;
    const source = "function handler(req) { return Response.text(\"ok\"); }\n";
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    try testing.expect(std.meta.eql(
        parser.type_store.checkpoint(),
        std.mem.zeroes(TypeSyntax.Store.Checkpoint),
    ));
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const typed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);

    var direct: ModuleAnalysisSession = .{};
    try direct.initSoundExtraction(allocator, typed, .{
        .source_types = .{ .direct = "empty-store-test.ts" },
        .strict = false,
    });
    defer direct.deinit();
    try direct.complete();
    try testing.expectEqual(
        type_env_mod.SourceTypeMode.direct,
        direct.type_env_storage.envPtr().?.sourceTypeMode().?,
    );

    var omitted: ModuleAnalysisSession = .{};
    try omitted.initSoundExtraction(allocator, typed, .{
        .source_types = .omitted,
        .strict = false,
    });
    defer omitted.deinit();
    try omitted.complete();
    try testing.expectEqual(
        type_env_mod.SourceTypeMode.omitted,
        omitted.type_env_storage.envPtr().?.sourceTypeMode().?,
    );

    var missing: ModuleAnalysisSession = .{};
    try missing.initSoundExtraction(
        allocator,
        ParsedModule.fromExisting(view, root, &atoms),
        .{ .source_types = .{ .direct = "missing-store-test.ts" }, .strict = false },
    );
    defer missing.deinit();
    try testing.expectError(error.DirectTypeSyntaxUnavailable, missing.complete());
    try testing.expectError(error.AnalysisAlreadyAttempted, missing.complete());
}

test "consumer entry points reject operational source failures before semantic absence" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const value = 1;\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);

    var poisoned_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var poisoned_pool = TypePool.init(poisoned_allocator.allocator());
    defer poisoned_pool.deinit(poisoned_allocator.allocator());
    try testing.expect(poisoned_allocator.has_induced_failure);
    var poisoned_env = TypeEnv.init(allocator, &poisoned_pool);
    defer poisoned_env.deinit();
    try testing.expectError(error.OutOfMemory, effect_inference.buildEffectFacts(
        allocator,
        view,
        null,
        parsed_state.root,
        .{ .type_source = .{ .direct = &poisoned_env } },
    ));

    var failed_env_allocator = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var failed_env_pool = TypePool.init(failed_env_allocator.allocator());
    defer failed_env_pool.deinit(failed_env_allocator.allocator());
    var failed_env = TypeEnv.init(failed_env_allocator.allocator(), &failed_env_pool);
    defer failed_env.deinit();
    try failed_env.ensureHealthy();
    try failed_env_pool.ensureHealthy();
    failed_env_allocator.fail_index = failed_env_allocator.alloc_index;
    failed_env.putTypeAlias("induced_failure", failed_env_pool.idx_string);
    try testing.expect(failed_env_allocator.has_induced_failure);
    try testing.expectError(error.OutOfMemory, failed_env.ensureHealthy());
    try failed_env_pool.ensureHealthy();
    try testing.expectError(error.OutOfMemory, effect_inference.buildEffectFacts(
        allocator,
        view,
        null,
        parsed_state.root,
        .{ .type_source = .{ .direct = &failed_env } },
    ));

    var healthy_pool = TypePool.init(allocator);
    defer healthy_pool.deinit(allocator);
    var healthy_env = TypeEnv.init(allocator, &healthy_pool);
    defer healthy_env.deinit();
    var empty_store = TypeSyntax.Store.init(allocator, "const value = 1;\n");
    defer empty_store.deinit();
    var source_atoms = AtomTable.init(allocator);
    defer source_atoms.deinit();
    try healthy_env.populateSourceTypes(.{ .direct = .{
        .module_path = "healthy-environment-test.ts",
        .store = &empty_store,
        .ir_view = view,
        .atoms = &source_atoms,
    } });
    var omitted_env_allocator = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var omitted_pool = TypePool.init(omitted_env_allocator.allocator());
    defer omitted_pool.deinit(omitted_env_allocator.allocator());
    var omitted_env = TypeEnv.init(omitted_env_allocator.allocator(), &omitted_pool);
    defer omitted_env.deinit();
    try omitted_env.populateSourceTypes(.omitted);
    try omitted_env.ensureHealthy();
    try omitted_pool.ensureHealthy();
    omitted_env_allocator.fail_index = omitted_env_allocator.alloc_index;
    omitted_env.putTypeAlias("induced_failure", omitted_pool.idx_string);
    try testing.expect(omitted_env_allocator.has_induced_failure);
    try testing.expectError(error.OutOfMemory, omitted_env.ensureHealthy());
    try omitted_pool.ensureHealthy();
    try testing.expectError(
        error.OutOfMemory,
        type_env_mod.ConsumerTypeSource.fromEnvironment(&omitted_env),
    );

    var omitted_pool_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var failed_omitted_pool = TypePool.init(omitted_pool_allocator.allocator());
    defer failed_omitted_pool.deinit(omitted_pool_allocator.allocator());
    try testing.expect(omitted_pool_allocator.has_induced_failure);
    var failed_omitted_pool_env = TypeEnv.init(allocator, &failed_omitted_pool);
    defer failed_omitted_pool_env.deinit();
    try failed_omitted_pool_env.populateSourceTypes(.omitted);
    try testing.expectError(
        error.OutOfMemory,
        type_env_mod.ConsumerTypeSource.fromEnvironment(&failed_omitted_pool_env),
    );

    var healthy_omitted_pool = TypePool.init(allocator);
    defer healthy_omitted_pool.deinit(allocator);
    var healthy_omitted_env = TypeEnv.init(allocator, &healthy_omitted_pool);
    defer healthy_omitted_env.deinit();
    try healthy_omitted_env.populateSourceTypes(.omitted);
    var wrong_mode = effect_inference.Analyzer.init(allocator, view, null);
    defer wrong_mode.deinit();
    wrong_mode.type_source = .{ .direct = &healthy_omitted_env };
    try testing.expectError(error.TypeSourceModeMismatch, wrong_mode.analyze(parsed_state.root));

    var builder_facts = try ModuleFacts.build(allocator, view, null, null);
    defer builder_facts.deinit();
    var builder_effects = try effect_inference.buildEffectFacts(allocator, view, null, parsed_state.root, .{});
    defer builder_effects.deinit(allocator);

    var other_pool = TypePool.init(allocator);
    defer other_pool.deinit(allocator);
    var other_env = TypeEnv.init(allocator, &other_pool);
    defer other_env.deinit();
    try other_env.populateSourceTypes(.{ .direct = .{
        .module_path = "other-environment-test.ts",
        .store = &empty_store,
        .ir_view = view,
        .atoms = &source_atoms,
    } });
    var wrong_environment = ContractBuilder.initForBuild(
        allocator,
        view,
        null,
        &healthy_env,
        null,
        &builder_facts,
        &builder_effects,
    );
    defer wrong_environment.deinit();
    wrong_environment.effect_facts = null;
    wrong_environment.source_types = .{ .direct = &other_env };
    try testing.expectError(error.TypeSourceEnvironmentMismatch, wrong_environment.build(
        "operational.ts",
        null,
        null,
        parsed_state.root,
        null,
        null,
    ));

    var poisoned_builder = ContractBuilder.initForBuild(
        allocator,
        view,
        null,
        &poisoned_env,
        null,
        &builder_facts,
        &builder_effects,
    );
    defer poisoned_builder.deinit();
    poisoned_builder.effect_facts = null;
    poisoned_builder.source_types = .{ .direct = &poisoned_env };
    try testing.expectError(error.OutOfMemory, poisoned_builder.build(
        "operational.ts",
        null,
        null,
        parsed_state.root,
        null,
        null,
    ));

    var healthy_builder = ContractBuilder.initForBuild(
        allocator,
        view,
        null,
        &healthy_env,
        null,
        &builder_facts,
        &builder_effects,
    );
    defer healthy_builder.deinit();
    healthy_builder.effect_facts = null;
    healthy_builder.source_types = .{ .direct = &healthy_env };
    try testing.expectError(error.CompletedEffectFactsRequired, healthy_builder.build(
        "operational.ts",
        null,
        null,
        parsed_state.root,
        null,
        null,
    ));
}

const directCallbackSource =
    \\type CryptoValue = Effects<string, "crypto">;
    \\function run(callback: (value: string) => CryptoValue, value: string): Effects<string, "crypto"> {
    \\  return callback(value);
    \\}
    \\function handler(req: Request): Response { return Response.text("ok"); }
;

fn expectDirectCallbackFacts(facts: *const EffectFacts) !void {
    var found = false;
    for (facts.all()) |function| {
        if (!std.mem.eql(u8, function.name, "run")) continue;
        try testing.expect(function.row.capabilities.contains(.crypto));
        try testing.expect(!function.row.lower_bound);
        try testing.expect(function.row.deterministic);
        found = true;
    }
    try testing.expect(found);
}

test "direct session population closes allocation failures without retry" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, directCallbackSource, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);
    const Run = struct {
        fn populate(run_allocator: std.mem.Allocator, module: ParsedModule) !void {
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(run_allocator, module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
            });
            defer analysis.deinit();
            analysis.complete() catch |err| {
                try testing.expectError(error.AnalysisAlreadyAttempted, analysis.complete());
                return err;
            };
            try testing.expectEqual(
                type_env_mod.SourceTypeMode.direct,
                analysis.type_env_storage.envPtr().?.sourceTypeMode().?,
            );
            try analysis.type_env_storage.envPtr().?.ensureHealthy();
            try analysis.type_env_storage.envPtr().?.pool.ensureHealthy();
        }
    };

    var counting = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    try Run.populate(counting.allocator(), parsed);
    try testing.expect(counting.alloc_index > 0);
    var failures: usize = 0;
    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        Run.populate(failing.allocator(), parsed) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            failures += 1;
            continue;
        };
        try testing.expect(!failing.has_induced_failure);
    }
    try testing.expectEqual(counting.alloc_index, failures);
}

test "direct callback effect projection closes every allocation failure" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, directCallbackSource, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);

    var marker_allocator = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var marker_storage: TypeEnvStorage = .{};
    defer marker_storage.deinit(marker_allocator.allocator());
    try marker_storage.initWithSource(marker_allocator.allocator(), .{ .direct = .{
        .module_path = "marker-test.ts",
        .store = &parser.type_store,
        .ir_view = view,
        .atoms = &atoms,
    } });
    {
        var marker_control = try effect_inference.buildEffectFacts(
            marker_allocator.allocator(),
            view,
            &atoms,
            root,
            .{ .type_source = .{ .direct = marker_storage.envPtr().? } },
        );
        defer marker_control.deinit(marker_allocator.allocator());
        try expectDirectCallbackFacts(&marker_control);
    }

    marker_allocator.fail_index = marker_allocator.alloc_index;
    try testing.expectError(error.OutOfMemory, effect_inference.buildEffectFacts(
        allocator,
        view,
        &atoms,
        root,
        .{ .type_source = .{ .direct = marker_storage.envPtr().? } },
    ));
    try testing.expect(marker_allocator.has_induced_failure);
    try marker_storage.envPtr().?.ensureHealthy();
    try marker_storage.envPtr().?.pool.ensureHealthy();

    var storage: TypeEnvStorage = .{};
    defer storage.deinit(allocator);
    try storage.initWithSource(allocator, .{ .direct = .{
        .module_path = "effect-facts-test.ts",
        .store = &parser.type_store,
        .ir_view = view,
        .atoms = &atoms,
    } });
    var module_facts = try ModuleFacts.build(allocator, view, &atoms, null);
    defer module_facts.deinit();
    const handler = handler_function_mod.findHandlerFunction(view, root);
    const Run = struct {
        fn project(
            run_allocator: std.mem.Allocator,
            ir_view: IrView,
            atom_table: *AtomTable,
            program: NodeIndex,
            env: *const TypeEnv,
            facts: *const ModuleFacts,
            selected_handler: ?NodeIndex,
        ) !void {
            var effects = try effect_inference.buildEffectFacts(
                run_allocator,
                ir_view,
                atom_table,
                program,
                .{
                    .module_facts = facts,
                    .type_source = .{ .direct = env },
                    .contract_projection = .{ .complete = .{
                        .selected_handler = selected_handler,
                    } },
                },
            );
            defer effects.deinit(run_allocator);
            try expectDirectCallbackFacts(&effects);
            _ = try effects.requireContract();
        }
    };

    var counting = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    try Run.project(
        counting.allocator(),
        view,
        &atoms,
        root,
        storage.envPtr().?,
        &module_facts,
        handler,
    );
    try testing.expect(counting.alloc_index > 0);
    var failures: usize = 0;
    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        Run.project(
            failing.allocator(),
            view,
            &atoms,
            root,
            storage.envPtr().?,
            &module_facts,
            handler,
        ) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            failures += 1;
            continue;
        };
        try testing.expect(!failing.has_induced_failure);
    }
    try testing.expectEqual(counting.alloc_index, failures);
}

test "direct extraction keeps attempted state across allocation failures" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, directCallbackSource, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);
    const Run = struct {
        const Outcome = enum {
            success,
            failed_before_effects,
            failed_after_effects,
        };

        fn control(base: std.mem.Allocator, module: ParsedModule) !usize {
            var counting = std.testing.FailingAllocator.init(base, .{
                .fail_index = std.math.maxInt(usize),
            });
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(counting.allocator(), module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
                .capture_export_effects = true,
            });
            defer analysis.deinit();
            try analysis.complete();
            const before = counting.alloc_index;
            var contract = try analysis.extractContract("direct-extraction.ts");
            defer contract.deinit(counting.allocator());
            var export_effects = analysis.takeExportEffects() orelse
                return error.ExportEffectsMissing;
            defer export_effects.deinit(counting.allocator());
            try testing.expectEqual(ModuleAnalysisSession.PassState.completed, analysis.extraction_state);
            try testing.expectEqual(@as(usize, 1), contract.function_effect_capsules.items.len);
            try testing.expectEqualStrings(
                "run",
                contract.function_effect_capsules.items[0].function,
            );
            return counting.alloc_index - before;
        }

        fn failAt(
            base: std.mem.Allocator,
            module: ParsedModule,
            offset: usize,
        ) !Outcome {
            var failing = std.testing.FailingAllocator.init(base, .{
                .fail_index = std.math.maxInt(usize),
            });
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(failing.allocator(), module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
                .capture_export_effects = true,
            });
            defer analysis.deinit();
            try analysis.complete();
            failing.fail_index = failing.alloc_index + offset;
            const result = analysis.extractContract("direct-extraction.ts");
            if (result) |contract_value| {
                var contract = contract_value;
                defer contract.deinit(failing.allocator());
                var export_effects = analysis.takeExportEffects() orelse
                    return error.ExportEffectsMissing;
                defer export_effects.deinit(failing.allocator());
                try testing.expect(!failing.has_induced_failure);
                return .success;
            } else |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expect(failing.has_induced_failure);
                try testing.expectEqual(ModuleAnalysisSession.PassState.attempted, analysis.extraction_state);
                try testing.expect(analysis.takeExportEffects() == null);
                try testing.expectError(
                    error.ContractExtractionAlreadyAttempted,
                    analysis.extractContract("direct-extraction.ts"),
                );
                try testing.expectEqual(
                    type_env_mod.SourceTypeMode.direct,
                    analysis.type_env_storage.envPtr().?.sourceTypeMode().?,
                );
                try analysis.type_env_storage.envPtr().?.ensureHealthy();
                try analysis.type_env_storage.envPtr().?.pool.ensureHealthy();
                return if (analysis.contract_effect_facts != null)
                    .failed_after_effects
                else
                    .failed_before_effects;
            }
        }
    };

    const allocation_count = try Run.control(allocator, parsed);
    try testing.expect(allocation_count > 0);
    var failures_before_effects: usize = 0;
    var failures_after_effects: usize = 0;
    for (0..allocation_count) |offset| {
        switch (try Run.failAt(allocator, parsed, offset)) {
            .success => {},
            .failed_before_effects => failures_before_effects += 1,
            .failed_after_effects => failures_after_effects += 1,
        }
    }
    try testing.expectEqual(allocation_count, failures_before_effects + failures_after_effects);
    try testing.expect(failures_before_effects > 0);
    try testing.expect(failures_after_effects > 0);
}

test "serialization failure preserves a completed direct extraction" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, directCallbackSource, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initSoundExtraction(
        allocator,
        ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store),
        .{ .source_types = .{ .direct = "effects-test.ts" }, .strict = false },
    );
    defer analysis.deinit();
    try analysis.complete();
    var contract = try analysis.extractContract("serialization.ts");
    defer contract.deinit(allocator);
    const baseline = try serializeContractForTest(allocator, &contract);
    defer allocator.free(baseline);
    try testing.expectError(error.AnalysisAlreadyAttempted, analysis.complete());
    try testing.expectError(
        error.ContractExtractionAlreadyAttempted,
        analysis.extractContract("serialization.ts"),
    );

    var no_resize = std.testing.FailingAllocator.init(allocator, .{ .resize_fail_index = 0 });
    var counting = std.testing.FailingAllocator.init(no_resize.allocator(), .{
        .fail_index = std.math.maxInt(usize),
    });
    const counted = try serializeContractForTest(counting.allocator(), &contract);
    counting.allocator().free(counted);
    try testing.expect(counting.alloc_index > 0);

    var failures: usize = 0;
    var failures_after_progress: usize = 0;
    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(no_resize.allocator(), .{ .fail_index = fail_index });
        const attempted = serializeContractForTest(failing.allocator(), &contract);
        if (attempted) |bytes| {
            defer failing.allocator().free(bytes);
            try testing.expect(!failing.has_induced_failure);
            try testing.expectEqualStrings(baseline, bytes);
        } else |err| {
            switch (err) {
                error.OutOfMemory, error.WriteFailed => {},
            }
            try testing.expect(failing.has_induced_failure);
            failures += 1;
            if (fail_index > 0) failures_after_progress += 1;
        }

        try testing.expectEqual(ModuleAnalysisSession.PassState.completed, analysis.extraction_state);
        try analysis.type_env_storage.envPtr().?.ensureHealthy();
        try analysis.type_env_storage.envPtr().?.pool.ensureHealthy();
        try testing.expectEqualStrings("serialization.ts", contract.handler.path);
        const after_failure = try serializeContractForTest(allocator, &contract);
        defer allocator.free(after_failure);
        try testing.expectEqualStrings(baseline, after_failure);
    }
    try testing.expectEqual(counting.alloc_index, failures);
    try testing.expectEqual(counting.alloc_index - 1, failures_after_progress);
}

test "public source contract extraction projects actual flow sinks" {
    const allocator = testing.allocator;
    const cases = [_]struct { source: []const u8, secret_safe: bool, injection_safe: bool }{
        .{ .source = "import { env } from 'zttp:env'; function handler(req: Request): Response { return Response.text(env('API_SECRET') ?? ''); }", .secret_safe = false, .injection_safe = true },
        .{ .source = "import { env } from 'zttp:env'; function handler(req: Request): Response { const unused = env('API_SECRET'); return Response.text('ok'); }", .secret_safe = true, .injection_safe = true },
        .{ .source = "function handler(req: Request): Response { return Response.html(req.url); }", .secret_safe = true, .injection_safe = false },
    };
    for (cases) |case| {
        var contract = try extractContract(allocator, case.source, "flow-projection.ts", .{});
        defer contract.deinit(allocator);
        try testing.expectEqual(case.secret_safe, contract.properties.?.no_secret_leakage);
        try testing.expectEqual(case.injection_safe, contract.properties.?.injection_safe);
    }
}

fn credentialProofTrace(arena: std.mem.Allocator, source: []const u8) !std.json.ObjectMap {
    const allocator = testing.allocator;
    const path = "proof-trace-fixture.ts";
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, path);
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var parsed = ParsedModule.fromAdmittedParser(&frontend.parser, accepted.root, accepted.atoms, path);
    parsed.scopes = accepted.scopes;
    var session: ModuleAnalysisSession = .{};
    try session.initFull(allocator, parsed, .{
        .source_types = .{ .direct = path },
        .strict = true,
        .select_flow = true,
    });
    defer session.deinit();
    try session.complete();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);

    const handler = handler_function_mod.findHandlerFunction(parsed.ir_view, parsed.root) orelse
        return error.HandlerNotFound;
    try session.prepareChecked(handler, .{ .module_facts = try session.facts() });
    var contract = try session.extractContract(path);
    defer contract.deinit(allocator);
    const checked = session.checkedModule() orelse return error.AnalysisPassUnavailable;
    const traces = try proof_trace_mod.collect(
        arena,
        &contract,
        checked.flowDiagnostics(),
        checked.defendedPaths(),
        parsed.ir_view,
        0,
        false,
    );
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    try proof_trace_mod.writeJson(&writer.writer, traces);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena, writer.written(), .{ .allocate = .alloc_always });
    const trace = json.object.get("no_credential_leakage") orelse return error.MissingTrace;
    try testing.expectEqualDeep(@as(?std.json.Value, .{ .bool = false }), trace.object.get("holds"));
    try testing.expectEqualDeep(
        @as(?std.json.Value, .{ .string = "credential data flows into response body or header" }),
        trace.object.get("summary"),
    );
    return trace.object;
}

test "typed proof trace publishes the constrained credential witness" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const trace = try credentialProofTrace(arena.allocator(),
        \\function handler(req: Request): Response {
        \\  if (req.method === "POST" && req.path === "/proof-fixture") {
        \\    return Response.text(String(req.headers.authorization));
        \\  }
        \\  return Response.text("ok");
        \\}
    );
    const example = trace.get("counterexample") orelse return error.MissingWitness;
    const request = example.object.get("request") orelse return error.MissingWitnessRequest;
    try testing.expectEqualDeep(@as(?std.json.Value, .{ .string = "POST" }), request.object.get("method"));
    try testing.expectEqualDeep(@as(?std.json.Value, .{ .string = "/proof-fixture" }), request.object.get("url"));
    try testing.expectEqualDeep(@as(?std.json.Value, .{ .bool = true }), request.object.get("hasAuthHeader"));
}

test "typed proof trace retains credential refusal without a constructive witness" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const trace = try credentialProofTrace(arena.allocator(),
        \\function handler(req: Request): Response {
        \\  if (req.path.length > 1) {
        \\    return Response.text(String(req.headers.authorization));
        \\  }
        \\  return Response.text("ok");
        \\}
    );
    try testing.expectEqual(@as(?std.json.Value, null), trace.get("counterexample"));
}

fn readFlowProjectionDependency(allocator: std.mem.Allocator, path: []const u8) modules_mod.module_graph.ReadFileError![]const u8 {
    if (!std.mem.endsWith(u8, path, "dep.ts")) return error.FileNotFound;
    return allocator.dupe(u8,
        \\import { env } from "zttp:env";
        \\export type SecretText = string;
        \\export function value(): SecretText { return env("API_SECRET") ?? ""; }
    );
}

test "public merged contracts omit flow claims for both clean and leaking imports" {
    const allocator = testing.allocator;
    const sources = [_][]const u8{
        "import { value } from './dep.ts'; function handler(req: Request): Response { return Response.text(value()); }",
        "import { value } from './dep.ts'; function handler(req: Request): Response { return Response.text('ok'); }",
    };
    for (sources) |source| {
        var contract = try extractContract(allocator, source, "/virtual/flow-projection.ts", .{ .strict = false, .read_file = readFlowProjectionDependency });
        defer contract.deinit(allocator);
        // Merged contracts contain capability facts, but no completed proof
        // profile. Absence cannot be projected as six vacuously true facts.
        try testing.expect(contract.properties == null);
        const json = try serializeContractForTest(allocator, &contract);
        defer allocator.free(json);
        try testing.expect(std.mem.find(u8, json, "\"properties\": null") != null);
    }
}

test "flow projection preserves independent determinism and retry constraints" {
    var contract = handler_contract_mod.emptyContract(try testing.allocator.dupe(u8, "projection.ts"));
    defer contract.deinit(testing.allocator);
    contract.properties = .{ .pure = true, .read_only = true, .stateless = true, .retry_safe = true, .deterministic = false, .has_egress = false };
    contract.properties.?.deterministic = false;
    contract.properties.?.retry_safe = true;
    projectFlowProperties(&contract, .{});
    try testing.expect(!contract.properties.?.deterministic);
    try testing.expect(!contract.properties.?.idempotent);
    contract.properties.?.deterministic = true;
    contract.properties.?.retry_safe = false;
    projectFlowProperties(&contract, .{});
    try testing.expect(contract.properties.?.deterministic);
    try testing.expect(!contract.properties.?.idempotent);
}

test "ModuleAnalysisSession leaves the flow properties unproven for a module with no handler" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "const value = 1;\n");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);

    var session: ModuleAnalysisSession = .{};
    try session.initSoundExtraction(allocator, parsed, .{ .strict = false, .flow = true });
    defer session.deinit();
    try session.complete();
    var contract = try session.extractContract("no-handler.ts");
    defer contract.deinit(allocator);
    const properties = contract.properties orelse return error.PropertiesMissing;
    try testing.expectEqual(false, properties.no_secret_leakage);
    try testing.expectEqual(false, properties.injection_safe);
    try testing.expect(!properties.deterministic);
}

// ---------------------------------------------------------------------------
// Builtin result types (U1a of the builtin result types plan)
//
// Each form is assigned to `type Nope = { zz: Bytes };`. A form with a
// type gets one ZTS200 whose message names that type. A form with no type
// gets none, which is how an untyped result passes today.
// ---------------------------------------------------------------------------

/// The one ZTS200 that `source` must report, with its exact message.
fn expectOneMismatch(source: []const u8, comptime message: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.type_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

/// `source` must report no type diagnostic.
fn expectNoTypeDiagnostic(source: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "builtin result: length of an array is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: length of a string literal is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = "abc".length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: length of a string is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = s.length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Math.floor of a number is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(n: number): number { const p: Nope = Math.floor(n); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Math.PI is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = Math.PI; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Number.MAX_SAFE_INTEGER is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = Number.MAX_SAFE_INTEGER; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: parseInt of a string and a radix is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = parseInt(s, 10); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Number of a string is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = Number(s); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Number.isInteger of a number is boolean" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(n: number): number { const p: Nope = Number.isInteger(n); return 0; }
    , "type 'boolean' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: String of a number is string" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(n: number): number { const p: Nope = String(n); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: indexOf on a string is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = s.indexOf("b"); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: split on a string is string array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = s.split(","); return 0; }
    , "type 'string[]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: toUpperCase on a string is string" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = s.toUpperCase(); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: repeat on a string is string or undefined" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = s.repeat(2); return 0; }
    , "type 'string | undefined' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Date.now is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = Date.now(); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: renderToString is string" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = renderToString("x"); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Headers get on a request is string or undefined" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(req: Request): number { const p: Nope = req.headers.get("x"); return 0; }
    , "type 'string | undefined' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Headers has on a request is boolean" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(req: Request): number { const p: Nope = req.headers.has("x"); return 0; }
    , "type 'boolean' is not assignable to type '{ zz: Bytes }'");
}

test "false proof F1: the length of an array is not a string" {
    try expectOneMismatch(
        \\function f(xs: number[]): number { const a: string = xs.length; return 0; }
    , "type 'number' is not assignable to type 'string'");
}

test "false proof F2: a header that may be missing is not a string" {
    try expectOneMismatch(
        \\function f(req: Request): number { const token: string = req.headers.get("x"); return 0; }
    , "type 'string | undefined' is not assignable to type 'string'");
}

test "builtin result: an argument of the wrong type is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = Math.floor(s); return 0; }
    , "Math.floor argument 1 must be a number, got 'string'");
}

test "builtin result: an argument that may be undefined is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(n: number | undefined): number { const p: Nope = Math.floor(n); return 0; }
    , "Math.floor argument 1 must be a number, got 'number | undefined'");
}

test "builtin result: a missing argument is ZTS202 and adds no result type" {
    try expectOneCountMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = Math.floor(); return 0; }
    , "Math.floor takes 1 argument(s), got 0");
}

test "builtin result: split with a separator that is not a string is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string, n: number): number { const p: Nope = s.split(n); return 0; }
    , "String.prototype.split argument 1 must be a string, got 'number'");
}

test "builtin result: the length of a string that may be undefined stays untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(s: string | undefined): number { const p: Nope = s.length; return 0; }
    );
}

test "builtin result: a parameter named Math keeps its own type" {
    try expectNoTypeDiagnostic(
        \\type M = { floor: (n: number) => string };
        \\function f(Math: M): string { const s: string = Math.floor(1); return s; }
    );
}

test "builtin result: a parameter named Math is not the builtin" {
    try expectOneMismatch(
        \\type M = { floor: (n: number) => string };
        \\type Nope = { zz: Bytes };
        \\function f(Math: M): number { const p: Nope = Math.floor(1); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: a top-level binding named Math is not the builtin" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function floorText(n: number): string { return "x"; }
        \\const Math = { floor: floorText };
        \\function f(): number { const p: Nope = Math.floor(1); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: a parameter named parseInt is not the builtin" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(parseInt: (s: string) => string): number { const p: Nope = parseInt("1"); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

// ---------------------------------------------------------------------------
// Builtin result types (U1b of the builtin result types plan): array
// receivers, argument shapes, JSON, Object, and Array. Each form is assigned
// to `Nope` as above.
// ---------------------------------------------------------------------------

test "builtin result: indexOf on an array is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.indexOf(1); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: includes on an array is boolean" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.includes(1); return 0; }
    , "type 'boolean' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: join on an array is string" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { const p: Nope = xs.join(","); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: join with a separator that is not a string is still string" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[], n: number): number { const p: Nope = xs.join(n); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: slice on an array is the receiver array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.slice(0, 1); return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: push on an array is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.push(1, 2); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: map is the array of the callback return type" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], cb: (n: number) => string): number { const p: Nope = xs.map(cb); return 0; }
    , "type 'string[]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: map with a callback that has no type stays untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], cb: (n: number) => unknown): number { const p: Nope = xs.map(cb); return 0; }
    );
}

test "builtin result: reduce with an initial value joins its type and the callback return" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], cb: (acc: number, n: number) => number): number { const p: Nope = xs.reduce(cb, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: reduce keeps the initial value type when it differs from the callback return" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], cb: (acc: string | number, n: number) => number): number { const p: Nope = xs.reduce(cb, ""); return 0; }
    , "type 'string | number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: map with a callback whose parameter does not accept the element is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[], cb: (n: number) => number): number { const p: Nope = xs.map(cb); return 0; }
    , "callback parameter '#1' is 'number', but map passes 'string'");
}

test "builtin result: reduce with an accumulator that does not accept the callback return is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], cb: (acc: string, n: number) => number): number { const p: Nope = xs.reduce(cb, ""); return 0; }
    , "callback parameter '#1' is 'string', but reduce passes 'number'");
}

/// The one ZTS201 (`missing_field`) that `source` must report, with its exact message and help.
fn expectOneMissingField(source: []const u8, comptime message: []const u8, comptime help: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.missing_field, diagnostics[0].kind);
            try testing.expectEqual(type_checker_mod.Severity.err, diagnostics[0].severity);
            try testing.expectEqualStrings(message, diagnostics[0].message);
            try testing.expectEqualStrings(help, diagnostics[0].help orelse return error.HelpMissing);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "string index: an index read on a string is ZTS201 with a repair" {
    try expectOneMissingField(
        \\function f(): number { const s: string = "ab"; const c: string = s[0]; return 0; }
    , "an index read on a string yields undefined", "use s.charAt(i) or s.slice(i, i + 1)");
}

test "string index: an index read on a string literal is ZTS201" {
    try expectOneMissingField(
        \\function f(): number { const c = "ab"[0]; return 0; }
    , "an index read on a string yields undefined", "use s.charAt(i) or s.slice(i, i + 1)");
}

test "string index: an index read on a string parameter is ZTS201" {
    try expectOneMissingField(
        \\function f(s: string): number { const c = s[1]; return 0; }
    , "an index read on a string yields undefined", "use s.charAt(i) or s.slice(i, i + 1)");
}

test "string index: charAt, slice, and length on a string report nothing" {
    try expectNoTypeDiagnostic(
        \\function f(s: string): number { const a: string = s.charAt(0); const b: string = s.slice(0, 1); return s.length; }
    );
}

test "string index: an index read on a string array keeps string or undefined" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { const p: Nope = xs[0]; return 0; }
    , "type 'string | undefined' is not assignable to type '{ zz: Bytes }'");
}

test "string index: an index read on a union of string and string array is string or undefined" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(x: string | string[]): number { const p: Nope = x[0]; return 0; }
    , "type 'string | undefined' is not assignable to type '{ zz: Bytes }'");
}

const non_record_member_message = "member does not exist on this type at runtime";
const non_record_member_help = "number, boolean, and Bytes values have no members; read Bytes with byteAt and bytesLength from zttp:bytes; strings and arrays have only the methods that docs/typescript.md lists";
const unknown_member_message = "a member read on an unknown value; narrow it first";
const unknown_member_help = "check the value with typeof, isDict, or a match arm before you read a member";
const union_call_message = "a member that some union member does not have is called; narrow the union first";
const union_call_help = "check the discriminant or the type before you call the member";

test "member access: toFixed on a number is ZTS201" {
    try expectOneMissingField(
        \\function f(n: number): number { const s = n.toFixed(2); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: toString on a number literal binding is ZTS201" {
    try expectOneMissingField(
        \\function f(): number { const n = 3; const s = n.toString(); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: a member read on a boolean is ZTS201" {
    try expectOneMissingField(
        \\function f(b: boolean): number { const x = b.foo; return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: a member call on a string that the runtime does not install is ZTS201" {
    try expectOneMissingField(
        \\function f(s: string): number { const x = s.foo(); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: sort on an array is ZTS201 because the runtime does not install it" {
    try expectOneMissingField(
        \\function f(xs: number[]): number { const ys = xs.sort(); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: reverse on an array is ZTS201 because the runtime does not install it" {
    try expectOneMissingField(
        \\function f(xs: number[]): number { const ys = xs.reverse(); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: a member that a tuple does not have is ZTS201" {
    try expectOneMissingField(
        \\function f(t: [number, string]): number { const x = t.foo; return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: trim on a union of string and string array is ZTS201" {
    try expectOneMissingField(
        \\function f(x: string | string[]): number { const y = x.trim(); return 0; }
    , non_record_member_message, non_record_member_help);
}

test "member access: slice on a union of string and string array is installed on both" {
    try expectNoTypeDiagnostic(
        \\function f(x: string | string[]): number { const y = x.slice(0, 1); return 0; }
    );
}

test "member access: a member call on an unknown value is ZTS201" {
    try expectOneMissingField(
        \\function f(u: unknown): number { const y = u.trim(); return 0; }
    , unknown_member_message, unknown_member_help);
}

test "member access: a member read on an unknown value reports nothing" {
    try expectNoTypeDiagnostic(
        \\function f(u: unknown): number { const y = u.foo; const z = u.foo.bar; return 0; }
    );
}

test "member access: a read on a union of named records types the shared field" {
    try expectOneMismatch(
        \\type A = { kind: "a"; n: number };
        \\type B = { kind: "b"; s: string };
        \\type Nope = { zz: Bytes };
        \\function f(x: A | B): number { const p: Nope = x.kind; return 0; }
    , "type '\"a\" | \"b\"' is not assignable to type '{ zz: Bytes }'");
}

test "member access: trim on the unknown result of dictGet over a Dict from isDict is ZTS201" {
    try expectOneMissingField(
        \\import { dictGet } from "zttp:collections";
        \\function f(u: unknown): number { if (isDict(u)) { const v = dictGet(u, "k"); const y = v.trim(); } return 0; }
    , unknown_member_message, unknown_member_help);
}

test "member access: trim on the typed result of dictGet is left to the absent read check" {
    try expectNoTypeDiagnostic(
        \\import { dictEmpty, dictSet, dictGet } from "zttp:collections";
        \\function f(): number { const d = dictSet(dictEmpty(), "k", 5); const v = dictGet(d, "k"); const y = v.trim(); return 0; }
    );
}

test "member access: a typeof guard gives an unknown value a member" {
    try expectNoTypeDiagnostic(
        \\function f(u: unknown): number { if (typeof u === "string") { const y = u.trim(); } return 0; }
    );
}

test "member access: a member that a union of records lacks is ZTS201 when called" {
    try expectOneMissingField(
        \\type A = { kind: "a"; f: (n: number) => number };
        \\type B = { kind: "b"; g: number };
        \\function run(x: A | B): number { return x.f(2); }
    , union_call_message, union_call_help);
}

test "member access: a member that a record and a string do not share is ZTS201 when called" {
    try expectOneMissingField(
        \\type A = { f: (n: number) => number };
        \\function run(x: A | string): number { return x.f(2); }
    , union_call_message, union_call_help);
}

test "member access: a union member that lacks a read member makes the read optional" {
    try expectOneMismatch(
        \\type P = { age: number };
        \\type Nope = { zz: Bytes };
        \\function f(x: P | string): number { const a: Nope = x.age; return 0; }
    , "type 'number | undefined' is not assignable to type '{ zz: Bytes }'");
}

test "member access: string members, length, array methods, and tuple length report nothing" {
    try expectNoTypeDiagnostic(
        \\function f(s: string, xs: number[], t: [number, string], g: (n: number) => number): number {
        \\  const a = s.toUpperCase();
        \\  const b = s.length;
        \\  const c = xs.map(g);
        \\  const d = xs.length;
        \\  const e = t.length;
        \\  return 0;
        \\}
    );
}

test "member access: a record field that holds a function is still callable" {
    try expectNoTypeDiagnostic(
        \\type A = { f: (n: number) => number };
        \\function run(r: A): number { return r.f(2); }
    );
}

test "member access: a builtin constant reports nothing" {
    try expectNoTypeDiagnostic(
        \\function f(): number { return Math.PI; }
    );
}

// K1a: the types of the `zttp:collections` calls that read a Dict, and a Dict
// that a typed annotation reaches. Each form is assigned to
// `type Nope = { zz: Bytes };` so that the message prints its type.

test "dict types: dictEmpty is a Dict with no key and no value" {
    try expectOneMismatch(
        \\import { dictEmpty } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictEmpty(); return 0; }
    , "type 'Dict<never, never>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictSet on an empty Dict takes the widened key and value" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictSet(dictEmpty(), "a", 1); return 0; }
    , "type 'Dict<string, number>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictSet with a second value type joins the value types" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictSet(dictSet(dictEmpty(), "a", 1), "b", "two"); return 0; }
    , "type 'Dict<string, number | string>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictSet with a number key after a string key joins the key types" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictSet(dictSet(dictEmpty(), "a", 1), 2, 3); return 0; }
    , "type 'Dict<string | number, number>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictGet reads the value type or undefined" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet, dictGet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictGet(dictSet(dictSet(dictEmpty(), "a", 1), "b", "two"), "a"); return 0; }
    , "type 'number | string | undefined' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictGet on an empty Dict is undefined" {
    try expectOneMismatch(
        \\import { dictEmpty, dictGet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictGet(dictEmpty(), "x"); return 0; }
    , "type 'undefined' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictHas is boolean" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet, dictHas } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictHas(dictSet(dictEmpty(), "a", 1), "a"); return 0; }
    , "type 'boolean' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictRemove keeps the Dict type" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet, dictRemove } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictRemove(dictSet(dictEmpty(), "a", 1), "a"); return 0; }
    , "type 'Dict<string, number>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: dictEntries is an array of key and value pairs" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet, dictEntries } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = dictEntries(dictSet(dictEmpty(), "a", 1)); return 0; }
    , "type '[string, number][]' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: a Dict from isDict keeps dictGet unknown" {
    try expectOneMismatch(
        \\import { dictGet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(u: unknown): number { if (isDict(u)) { const p: Nope = dictGet(u, "a"); } return 0; }
    , "type 'unknown' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: a Dict built by dictSet reaches a typed annotation" {
    try expectNoTypeDiagnostic(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\function f(): number { const d: Dict<string, number> = dictSet(dictEmpty(), "a", 1); return 0; }
    );
}

test "dict types: an empty Dict reaches any typed annotation" {
    try expectNoTypeDiagnostic(
        \\import { dictEmpty } from "zttp:collections";
        \\function f(): number { const d: Dict<string, number> = dictEmpty(); return 0; }
    );
}

test "dict types: a Dict of number keys does not reach a Dict of string keys" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\function f(): number { const d: Dict<string, number> = dictSet(dictEmpty(), 2, 1); return 0; }
    , "type 'Dict<number, number>' is not assignable to type 'Dict<string, number>'");
}

test "dict types: dictGet accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictGet } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictGet(d, "a"); return 0; }
    );
}

test "dict types: dictHas accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictHas } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictHas(d, "a"); return 0; }
    );
}

test "dict types: dictSet accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictSet } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictSet(d, "a", 1); return 0; }
    );
}

test "dict types: dictRemove accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictRemove } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictRemove(d, "a"); return 0; }
    );
}

test "dict types: dictEntries accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictEntries } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictEntries(d); return 0; }
    );
}

test "dict types: dictMapValues accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictMapValues } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictMapValues(d, (x, k) => x); return 0; }
    );
}

test "dict types: dictFilter accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictFilter } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictFilter(d, (x, k) => true); return 0; }
    );
}

test "dict types: dictFold accepts a Dict of string keys" {
    try expectNoTypeDiagnostic(
        \\import { dictFold } from "zttp:collections";
        \\function f(d: Dict<string, number>): number { const v = dictFold(d, (acc, x, k) => acc, 0); return 0; }
    );
}

test "dict types: an unannotated let of an empty Dict takes a Dict with entries" {
    try expectNoTypeDiagnostic(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\function f(): number { let d = dictEmpty(); d = dictSet(d, "a", 1); return 0; }
    );
}

test "dict types: an unannotated let of an empty Dict takes a loop accumulator" {
    try expectNoTypeDiagnostic(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\function f(): number { let d = dictEmpty(); for (const k of ["a", "b"]) { d = dictSet(d, k, 1); } return 0; }
    );
}

test "dict types: a let of a Dict with entries keeps its type as a let of an array does" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet } from "zttp:collections";
        \\function f(): number { let d = dictSet(dictEmpty(), "a", 1); d = dictSet(d, "b", "x"); return 0; }
    , "type 'Dict<string, number | string>' is not assignable to type 'Dict<string, number>'");
}

test "dict types: a const of an empty Dict keeps the empty Dict type" {
    try expectOneMismatch(
        \\import { dictEmpty } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const d = dictEmpty(); const p: Nope = d; return 0; }
    , "type 'Dict<never, never>' is not assignable to type '{ zz: Bytes }'");
}

test "dict types: a union of two Dict types keeps the declared dictGet type" {
    try expectOneMismatch(
        \\import { dictEmpty, dictSet, dictGet } from "zttp:collections";
        \\type Nope = { zz: Bytes };
        \\function f(c: boolean): number {
        \\  const d = c ? dictSet(dictEmpty(), "a", 1) : dictSet(dictEmpty(), "a", "x");
        \\  const p: Nope = dictGet(d, "a");
        \\  return 0;
        \\}
    , "type 'unknown' is not assignable to type '{ zz: Bytes }'");
}

// K1b: the callbacks of `dictFold`, `dictMapValues`, and `dictFilter` over a
// typed Dict. The runtime passes `(accumulator, value, key)` to the fold and
// `(value, key)` to the other two.

const dict_callback_setup =
    \\import { dictEmpty, dictSet, dictFold, dictMapValues, dictFilter } from "zttp:collections";
    \\type Nope = { zz: Bytes };
    \\
;

test "dict callbacks: dictFold with a seeded accumulator is that type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { const p: Nope = dictFold(d, (acc, value, key) => acc + value, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: the fold target returns a number" {
    try expectNoTypeDiagnostic(dict_callback_setup ++
        \\function f(): number {
        \\  const d = dictSet(dictSet(dictEmpty(), "a", 1), "b", 2);
        \\  return dictFold(d, (acc, value, key) => acc + value, 0);
        \\}
    );
}

test "dict callbacks: dictFold binds the value parameter to the value type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc, value, key) => { const p: Nope = value; return acc; }, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictFold binds the key parameter to the key type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc, value, key) => { const p: Nope = key; return acc; }, 0); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictFold binds the accumulator to the widened seed" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc, value, key) => { const p: Nope = acc; return acc; }, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: a fold callback that returns another type refuses the callback and leaves the result unknown" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 2), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.type_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings("dictFold callback returns 'string', but its accumulator is 'number'", diagnostics[0].message);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.type_mismatch, diagnostics[1].kind);
            try testing.expectEqualStrings("type 'unknown' is not assignable to type '{ zz: Bytes }'", diagnostics[1].message);
        }
    };
    try withSession(testing.allocator, dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { const p: Nope = dictFold(d, (acc, value, key) => String(value), 0); return 0; }
    , Probe.run);
}

test "dict callbacks: an annotated fold parameter that refuses the value is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc: number, v: string, k: string): number => acc, 0); return 0; }
    , "callback parameter 'v' is 'string', but dictFold passes 'number'");
}

test "dict callbacks: an annotated fold parameter that refuses the key is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc: number, v: number, k: number): number => acc, 0); return 0; }
    , "callback parameter 'k' is 'number', but dictFold passes 'string'");
}

test "dict callbacks: an annotated fold accumulator that refuses the seed is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc: string, v: number, k: string): string => acc, 0); return 0; }
    , "callback parameter 'acc' is 'string', but dictFold passes 'number'");
}

test "dict callbacks: an annotated fold accumulator that refuses the callback result is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (acc: number, v: number, k: string) => String(v), 0); return 0; }
    , "callback parameter 'acc' is 'number', but dictFold passes 'string'");
}

test "dict callbacks: a named fold callback that accepts what the runtime passes is clean" {
    try expectNoTypeDiagnostic(dict_callback_setup ++
        \\function g(acc: number, v: number, k: string): number { return acc + v; }
        \\function f(d: Dict<string, number>): number { return dictFold(d, g, 0); }
    );
}

test "dict callbacks: a named fold callback that refuses the value is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function g(acc: number, v: string, k: string): number { return acc; }
        \\function f(d: Dict<string, number>): number { dictFold(d, g, 0); return 0; }
    , "callback parameter '#2' is 'string', but dictFold passes 'number'");
}

test "dict callbacks: a fold callback that requires four parameters is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFold(d, (a: number, v: number, k: string, e: number): number => a, 0); return 0; }
    , "callback parameter 'e' is 'number', but dictFold passes 'undefined'");
}

test "dict callbacks: dictMapValues is a Dict of the callback result" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { const p: Nope = dictMapValues(d, (v, k) => String(v)); return 0; }
    , "type 'Dict<string, string>' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictMapValues binds the key parameter to the key type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictMapValues(d, (v, k) => { const p: Nope = k; return v; }); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: an annotated dictMapValues parameter that refuses the value is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictMapValues(d, (v: string, k: string) => v); return 0; }
    , "callback parameter 'v' is 'string', but dictMapValues passes 'number'");
}

test "dict callbacks: dictMapValues over an empty Dict is the empty Dict" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(): number { const p: Nope = dictMapValues(dictEmpty(), (v, k) => 1); return 0; }
    , "type 'Dict<never, never>' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictFold over an empty Dict is the widened seed" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(): number { const p: Nope = dictFold(dictEmpty(), (acc, value, key) => acc + value, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictFilter keeps the Dict type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { const p: Nope = dictFilter(d, (v, k) => v > 1); return 0; }
    , "type 'Dict<string, number>' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: dictFilter binds the value parameter to the value type" {
    try expectOneMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFilter(d, (v, k) => { const p: Nope = v; return true; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "dict callbacks: a dictFilter callback that returns a number is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFilter(d, (v, k) => v); return 0; }
    , "argument type does not match parameter type: expected () => boolean, got () => number");
}

test "dict callbacks: an annotated dictFilter parameter that refuses the value is ZTS203" {
    try expectOneArgMismatch(dict_callback_setup ++
        \\function f(d: Dict<string, number>): number { dictFilter(d, (v: string, k: string) => true); return 0; }
    , "callback parameter 'v' is 'string', but dictFilter passes 'number'");
}

test "dict callbacks: a named dictFilter callback that accepts what the runtime passes is clean" {
    try expectNoTypeDiagnostic(dict_callback_setup ++
        \\function big(v: number, k: string): boolean { return v > 1; }
        \\function f(d: Dict<string, number>): number { dictFilter(d, big); return 0; }
    );
}

test "dict callbacks: arithmetic on the value of a Dict from isDict is refused" {
    try expectArithCounts(dict_callback_setup ++
        \\function f(u: unknown): number { if (isDict(u)) { dictFold(u, (acc, value, key) => acc + value, 0); } return 0; }
    , 0, 2);
}

test "dict callbacks: a callback over a union of Dict types keeps today's behavior" {
    try expectNoTypeDiagnostic(dict_callback_setup ++
        \\function f(c: boolean): number {
        \\  const d = c ? dictSet(dictEmpty(), "a", 1) : dictSet(dictEmpty(), "a", "x");
        \\  dictFold(d, (acc, value, key) => acc, 0);
        \\  return 0;
        \\}
    );
}

test "builtin result: an array method on a receiver that may be undefined stays untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[] | undefined): number { const p: Nope = xs.slice(0, 1); return 0; }
    );
}

test "builtin result: an array method through an optional chain stays untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs?.slice(0, 1); return 0; }
    );
}

test "builtin result: JSON.parse is refused as an unpublished ambient global" {
    // JSON left `known_globals.names`, so the strict checker names the object
    // and the call has no builtin result type.
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.strictDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(strict_checker_mod.DiagnosticKind.unpublished_ambient_global, diagnostics[0].kind);
            try testing.expectEqualStrings("unpublished ambient global 'JSON'", diagnostics[0].message);
            const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(@as(u32, 1), location.line);
            try testing.expectEqual(@as(u32, 43), location.column);
        }
    };
    try withSession(testing.allocator,
        \\function f(s: string): number { const p = JSON.parse(s); return 0; }
    , Probe.run);
}

test "for-of binding: a loop variable named like a builtin function does not take its signature" {
    // `isDict` here is a number. The call must be untyped, as it is for a
    // loop variable with any other name, and not typed as the builtin.
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.strictDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(strict_checker_mod.DiagnosticKind.implicit_unknown, diagnostics[0].kind);
            try testing.expectEqualStrings("call result has implicit unknown type", diagnostics[0].message);
            const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(@as(u32, 3), location.line);
            try testing.expectEqual(@as(u32, 18), location.column);
        }
    };
    try withSession(testing.allocator,
        \\function f(xs: number[]): boolean {
        \\  for (const isDict of xs) {
        \\    return isDict(5);
        \\  }
        \\  return false;
        \\}
    , Probe.run);
}

/// The one strict diagnostic of `session`: ZTS630 at `line:column` with
/// `message`.
fn expectOneInitializerEffect(session: Session, line: u32, column: u32, message: []const u8) !void {
    const diagnostics = session.resolved.strictDiagnostics();
    try testing.expectEqual(@as(usize, 1), diagnostics.len);
    try testing.expectEqual(strict_checker_mod.DiagnosticKind.effectful_module_initializer, diagnostics[0].kind);
    try testing.expectEqualStrings(message, diagnostics[0].message);
    const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(line, location.line);
    try testing.expectEqual(column, location.column);
}

test "module initializer: a helper that writes a module array through a parameter is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 6, 22, "a top-level initializer must be pure, and this one writes a value that can be module state");
        }
    };
    try withSession(testing.allocator,
        \\const log: number[] = [];
        \\function add(xs: number[]): number {
        \\  xs.push(1);
        \\  return xs.length;
        \\}
        \\const n: number = add(log);
    , Probe.run);
}

test "module initializer: a call of a function held in a record field is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 5, 26, "a top-level initializer must be pure, and this one calls a function whose body this module cannot read");
        }
    };
    try withSession(testing.allocator,
        \\function stamp(): number {
        \\  return Date.now();
        \\}
        \\const ops = { run: stamp };
        \\const t: number = ops.run();
    , Probe.run);
}

test "module initializer: a helper that fills a fresh local array is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function build(n: number): number[] {
        \\  const out: number[] = [];
        \\  for (const i of range(n)) {
        \\    out.push(i * 2);
        \\  }
        \\  return out;
        \\}
        \\const table: number[] = build(3);
    , Probe.run);
}

/// The one strict diagnostic of `session`: ZTS630 at `line:column`, naming
/// `name` as the later declaration that the initializer reaches.
fn expectOneInitializerReach(session: Session, line: u32, column: u32, comptime name: []const u8) !void {
    try expectOneInitializerEffect(session, line, column, "a top-level initializer must not reach '" ++ name ++ "', which the module declares at or after it");
}

test "later module declaration: a call of a function declared further down is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function first(): number {
        \\  return second();
        \\}
        \\function second(): number {
        \\  return 1;
        \\}
    , Probe.run);
}

test "later module declaration: mutual recursion is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function isEven(n: number): boolean {
        \\  if (n === 0) {
        \\    return true;
        \\  }
        \\  return isOdd(n - 1);
        \\}
        \\function isOdd(n: number): boolean {
        \\  if (n === 0) {
        \\    return false;
        \\  }
        \\  return isEven(n - 1);
        \\}
    , Probe.run);
}

test "later module declaration: a function body that reads a later module const is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function read(): number {
        \\  return later;
        \\}
        \\const later: number = 5;
    , Probe.run);
}

test "later module declaration: a call of a later function has its declared return type" {
    try expectOneArgMismatch(
        \\function takeNumber(n: number): number {
        \\  return n;
        \\}
        \\function first(): number {
        \\  return takeNumber(second());
        \\}
        \\function second(): string {
        \\  return "a";
        \\}
    , "argument type does not match parameter type: expected number, got string");
}

test "later module declaration: an initializer that calls a function which calls a later function is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerReach(session, 4, 28, "second");
        }
    };
    try withSession(testing.allocator,
        \\function first(): number {
        \\  return second();
        \\}
        \\const early: number = first();
        \\function second(): number {
        \\  return 1;
        \\}
    , Probe.run);
}

test "later module declaration: an initializer that calls a function which reads a later const is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerReach(session, 4, 24, "later");
        }
    };
    try withSession(testing.allocator,
        \\function f(): number {
        \\  return later;
        \\}
        \\const early: number = f();
        \\const later: number = 5;
    , Probe.run);
}

test "later module declaration: an initializer that names a later const is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerReach(session, 1, 19, "b");
        }
    };
    try withSession(testing.allocator,
        \\const a: number = b;
        \\const b: number = 1;
    , Probe.run);
}

test "later module declaration: an initializer that reaches only earlier declarations is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\const base: number = 5;
        \\function f(): number {
        \\  return base;
        \\}
        \\const early: number = f();
        \\const later: number = 6;
    , Probe.run);
}

test "later module declaration: a builtin callback that reads a later const is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerReach(session, 4, 29, "later");
        }
    };
    try withSession(testing.allocator,
        \\function g(n: number): number {
        \\  return later;
        \\}
        \\const xs: number[] = [1].map(g);
        \\const later: number = 6;
    , Probe.run);
}

test "later module declaration: an unknown name is still refused with ZTS629" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.strictDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(strict_checker_mod.DiagnosticKind.unpublished_ambient_global, diagnostics[0].kind);
            try testing.expectEqualStrings("unpublished ambient global 'nowhere'", diagnostics[0].message);
        }
    };
    try withSession(testing.allocator,
        \\function first(): number {
        \\  const n: number = nowhere;
        \\  return n;
        \\}
    , Probe.run);
}

test "later module declaration: a local declared later in the same function is still refused with ZTS629" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.strictDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(strict_checker_mod.DiagnosticKind.unpublished_ambient_global, diagnostics[0].kind);
            try testing.expectEqualStrings("unpublished ambient global 'later'", diagnostics[0].message);
        }
    };
    try withSession(testing.allocator,
        \\function first(): number {
        \\  const early: number = later;
        \\  const later: number = 1;
        \\  return early;
        \\}
    , Probe.run);
}

const callback_refusal = "a top-level initializer must not pass a function to a call, because module initialization does not run a callback";

test "module initializer callback: an arrow passed to map is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 2, 27, callback_refusal);
        }
    };
    try withSession(testing.allocator,
        \\const xs: number[] = [1, 2, 3];
        \\const b: number[] = xs.map((x: number): number => x * 2);
    , Probe.run);
}

test "module initializer callback: a named function passed to filter is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 4, 39, callback_refusal);
        }
    };
    try withSession(testing.allocator,
        \\function isBig(n: number): boolean {
        \\  return n > 1;
        \\}
        \\const big: number[] = [1, 2, 3].filter(isBig);
    , Probe.run);
}

test "module initializer callback: a helper that calls map, called from an initializer, is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 4, 28, callback_refusal);
        }
    };
    try withSession(testing.allocator,
        \\function doubled(xs: number[]): number[] {
        \\  return xs.map((x: number): number => x * 2);
        \\}
        \\const b: number[] = doubled([1, 2, 3]);
    , Probe.run);
}

test "module initializer callback: a helper two calls down that calls map is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 7, 26, callback_refusal);
        }
    };
    try withSession(testing.allocator,
        \\function doubled(xs: number[]): number[] {
        \\  return xs.map((x: number): number => x * 2);
        \\}
        \\function outer(): number[] {
        \\  return doubled([1, 2, 3]);
        \\}
        \\const b: number[] = outer();
    , Probe.run);
}

test "module initializer callback: the same calls inside a function are admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function isBig(n: number): boolean {
        \\  return n > 1;
        \\}
        \\export function handler(req: Request): Response {
        \\  const xs: number[] = [1, 2, 3];
        \\  const a: number[] = xs.map((x: number): number => x * 2);
        \\  const b: number[] = xs.filter(isBig);
        \\  return Response.text(String(a.length + b.length));
        \\}
    , Probe.run);
}

test "module initializer callback: an initializer that calls a pure module function with no callback is admitted" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\function double(n: number): number {
        \\  return n * 2;
        \\}
        \\const d: number = double(2);
        \\const xs: number[] = [1, 2, 3];
        \\const total: number = xs.length + d;
    , Probe.run);
}

test "result error type: the error of err(5) is not a string at a string parameter" {
    try expectOneArgMismatch(
        \\import { err } from "zttp:result";
        \\function shout(s: string): string {
        \\  return s.toUpperCase();
        \\}
        \\function f(): number {
        \\  const r = err(5);
        \\  if (!r.ok) {
        \\    const e = r.error;
        \\    if (e !== undefined) {
        \\      const t = shout(e);
        \\    }
        \\  }
        \\  return 0;
        \\}
    , "argument type does not match parameter type: expected string, got number");
}

test "result error type: the error of jwtVerify is a string at a string parameter" {
    try expectNoTypeDiagnostic(
        \\import { jwtVerify } from "zttp:auth";
        \\function shout(s: string): string {
        \\  return s.toUpperCase();
        \\}
        \\function f(token: string): number {
        \\  const r = jwtVerify(token, "secret");
        \\  if (!r.ok) {
        \\    const e = r.error;
        \\    if (e !== undefined) {
        \\      const t = shout(e);
        \\    }
        \\  }
        \\  return 0;
        \\}
    );
}

test "result error type: the error of parseJson is not a string" {
    try expectOneMismatch(
        \\import { parseJson } from "zttp:json";
        \\function f(text: string): number {
        \\  const s: string = parseJson(text).error;
        \\  return 0;
        \\}
    , "type 'unknown' is not assignable to type 'string'");
}

test "result error type: a Result with an unknown error is accepted as a Result argument" {
    try expectNoTypeDiagnostic(
        \\import { err, mapResult } from "zttp:result";
        \\function f(): number {
        \\  const r = mapResult(err(5), (v) => v);
        \\  return 0;
        \\}
    );
}

test "result shape: a record literal is not a Result at mapResult" {
    try expectOneArgMismatch(
        \\import { mapResult } from "zttp:result";
        \\function f(): number {
        \\  const r = mapResult({ ok: true, value: 21 }, (n: number) => String(n));
        \\  return 0;
        \\}
    , "mapResult argument 1 must be a Result, got '{ ok: true; value: 21 }'");
}

test "result shape: collectAll of non-Results is ZTS203" {
    try expectOneArgMismatch(
        \\import { collectAll } from "zttp:result";
        \\function f(): number {
        \\  const r = collectAll([1, 2]);
        \\  return 0;
        \\}
    , "collectAll argument 1 must be an array of Results, got '[1, 2]'");
}

test "result shape: an andThen callback that returns a number is ZTS203" {
    try expectOneArgMismatch(
        \\import { andThen, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = andThen(ok(1), (n) => 5);
        \\  return 0;
        \\}
    , "andThen callback must return a Result, got '5'");
}

test "result shape: a named andThen callback that adds to its parameter is ZTS203" {
    try expectOneArgMismatch(
        \\import { andThen, ok } from "zttp:result";
        \\function inc(n: number): number { return n + 1; }
        \\function f(): number {
        \\  const r = andThen(ok(1), inc);
        \\  return 0;
        \\}
    , "andThen callback must return a Result, got 'number'");
}

test "result shape: a named orElse callback that returns a string is ZTS203" {
    try expectOneArgMismatch(
        \\import { err, orElse } from "zttp:result";
        \\function recover(e: unknown): string { return "x"; }
        \\function f(): number {
        \\  const r = orElse(err("x"), recover);
        \\  return 0;
        \\}
    , "orElse callback must return a Result, got 'string'");
}

test "result shape: a number is not a Result at unwrapOr" {
    try expectOneArgMismatch(
        \\import { unwrapOr } from "zttp:result";
        \\function f(): number {
        \\  const r = unwrapOr(5, 0);
        \\  return 0;
        \\}
    , "unwrapOr argument 1 must be a Result, got '5'");
}

test "result shape: collectAll of Results has no diagnostic" {
    try expectNoTypeDiagnostic(
        \\import { collectAll, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = collectAll([ok(1), ok(2)]);
        \\  return 0;
        \\}
    );
}

test "result shape: collectAll of mixed ok and err has no diagnostic" {
    try expectNoTypeDiagnostic(
        \\import { collectAll, err, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = collectAll([ok(1), err("first"), err("second")]);
        \\  return 0;
        \\}
    );
}

test "result shape: collectAll of an empty array has no diagnostic" {
    try expectNoTypeDiagnostic(
        \\import { collectAll } from "zttp:result";
        \\function f(): number {
        \\  const r = collectAll([]);
        \\  return 0;
        \\}
    );
}

test "result shape: an andThen callback that returns a Result has no diagnostic" {
    try expectNoTypeDiagnostic(
        \\import { andThen, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = andThen(ok(1), (n) => ok(2));
        \\  return 0;
        \\}
    );
}

test "result shape: a Result from a module export is accepted at mapResult" {
    try expectNoTypeDiagnostic(
        \\import { mapResult } from "zttp:result";
        \\import { parseJson } from "zttp:json";
        \\function f(text: string): number {
        \\  const r = mapResult(parseJson(text), (v) => v);
        \\  return 0;
        \\}
    );
}

test "result type: ok(21) carries the number value and a never error" {
    try expectOneMismatch(
        \\import { ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = ok(21); return 0; }
    , "type '{ ok: boolean; value?: number; error?: never; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result type: err(\"x\") carries the string error and a never value" {
    try expectOneMismatch(
        \\import { err } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = err("x"); return 0; }
    , "type '{ ok: boolean; value?: never; error?: string; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result type: unwrapOr of ok(21) and 0 is number" {
    try expectOneMismatch(
        \\import { ok, unwrapOr } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = unwrapOr(ok(21), 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "result type: unwrapOr of err(\"x\") and -1 is number" {
    try expectOneMismatch(
        \\import { err, unwrapOr } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = unwrapOr(err("x"), -1); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "result type: unwrapOr of ok(21) and a string is a union" {
    try expectOneMismatch(
        \\import { ok, unwrapOr } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = unwrapOr(ok(21), "none"); return 0; }
    , "type 'number | string' is not assignable to type '{ zz: Bytes }'");
}

test "result type: a ternary of ok and err is one Result record" {
    try expectOneMismatch(
        \\import { err, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(flag: boolean): number {
        \\  const r = flag ? ok(1) : err("x");
        \\  const p: Nope = r;
        \\  return 0;
        \\}
    , "type '{ ok: boolean; value?: number; error?: string; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result type: the value of a joined Result reads as number after the ok guard" {
    try expectOneMismatch(
        \\import { err, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(flag: boolean): number {
        \\  const r = flag ? ok(1) : err("x");
        \\  if (r.ok) {
        \\    const p: Nope = r.value;
        \\  }
        \\  return 0;
        \\}
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "result type: a local function named ok keeps its own type" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function ok(x: number): string { return "x"; }
        \\function f(): number { const p: Nope = ok(21); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: an andThen callback that adds to its parameter is ZTS203" {
    try expectOneArgMismatch(
        \\import { andThen, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = andThen(ok(1), (n) => n + 1);
        \\  return 0;
        \\}
    , "andThen callback must return a Result, got 'number'");
}

test "result combinator: an annotated andThen callback that adds to its parameter is ZTS203" {
    try expectOneArgMismatch(
        \\import { andThen, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = andThen(ok(1), (n: number) => n + 1);
        \\  return 0;
        \\}
    , "andThen callback must return a Result, got 'number'");
}

test "result combinator: a reduce callback that returns the element under a string accumulator is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): number { [1, 2].reduce((acc: string, n: number) => n, ""); return 0; }
    , "callback parameter 'acc' is 'string', but reduce passes 'number'");
}

test "result combinator: mapResult of ok(21) and a doubling callback is a number Result" {
    try expectOneMismatch(
        \\import { mapResult, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = mapResult(ok(21), (n) => n * 2); return 0; }
    , "type '{ ok: boolean; value?: number; error?: never; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: a mapResult callback parameter takes the value type" {
    try expectOneMismatch(
        \\import { mapResult, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = mapResult(ok(21), (n) => { const s: string = n; return s; });
        \\  return 0;
        \\}
    , "type 'number' is not assignable to type 'string'");
}

test "result combinator: an annotated mapResult callback that refuses the value is ZTS203" {
    try expectOneArgMismatch(
        \\import { mapResult, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = mapResult(ok(21), (s: string) => s);
        \\  return 0;
        \\}
    , "callback parameter 's' is 'string', but mapResult passes 'number'");
}

test "result combinator: a named mapResult callback that refuses the value is ZTS203" {
    try expectOneArgMismatch(
        \\import { mapResult, ok } from "zttp:result";
        \\function up(s: string): string { return s; }
        \\function f(): number {
        \\  const r = mapResult(ok(21), up);
        \\  return 0;
        \\}
    , "callback parameter '#1' is 'string', but mapResult passes 'number'");
}

test "result combinator: an annotated mapResult callback that accepts the value has no diagnostic" {
    try expectNoTypeDiagnostic(
        \\import { mapResult, ok } from "zttp:result";
        \\function f(): number {
        \\  const r = mapResult(ok(21), (n: number) => String(n));
        \\  return 0;
        \\}
    );
}

test "result combinator: mapError of err(\"boom\") and a join callback has a string error" {
    try expectOneMismatch(
        \\import { err, mapError } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = mapError(err("boom"), (e) => [e, "!"].join("")); return 0; }
    , "type '{ ok: boolean; value?: never; error?: string; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: andThen of ok(1) and a string Result is a string Result with a never error" {
    try expectOneMismatch(
        \\import { andThen, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = andThen(ok(1), (n) => ok(String(n))); return 0; }
    , "type '{ ok: boolean; value?: string; error?: never; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: orElse of err(\"x\") and ok(0) is a number Result with a never error" {
    try expectOneMismatch(
        \\import { err, ok, orElse } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = orElse(err("x"), (e) => ok(0)); return 0; }
    , "type '{ ok: boolean; value?: number; error?: never; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: collectAll of an ok and an err is a number array Result with a string error" {
    try expectOneMismatch(
        \\import { collectAll, err, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = collectAll([ok(1), err("e")]); return 0; }
    , "type '{ ok: boolean; value?: number[]; error?: string; errors?: never }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: collectAll of an empty array keeps the table record" {
    try expectOneMismatch(
        \\import { collectAll } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number { const p: Nope = collectAll([]); return 0; }
    , "type '{ ok: boolean; value?: unknown; error?: unknown; errors?: unknown }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: an andThen callback parameter takes the number value of a mapResult chain" {
    try expectOneMismatch(
        \\import { andThen, mapResult, ok } from "zttp:result";
        \\type Nope = { zz: Bytes };
        \\function f(): number {
        \\  const doubled = mapResult(ok(21), (n) => n * 2);
        \\  const chained = andThen(doubled, (m) => { const q: Nope = m; return ok(m + 1); });
        \\  return 0;
        \\}
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: an annotated mapError callback is not refused when the payload may sit under errors" {
    try expectNoTypeDiagnostic(
        \\import { err, mapError } from "zttp:result";
        \\function f(): number {
        \\  const r = mapError(err("boom"), (e: string) => e);
        \\  return 0;
        \\}
    );
}

test "result errors: a validateJson error read after the failure guard may be undefined" {
    try expectOneArgMismatch(
        \\import { validateJson } from "zttp:validate";
        \\function shout(s: string): string {
        \\  return s.toUpperCase();
        \\}
        \\function f(text: string): number {
        \\  const r = validateJson("user", text);
        \\  if (!r.ok) {
        \\    const t = shout(r.error);
        \\  }
        \\  return 0;
        \\}
    , "argument type does not match parameter type: expected string, got string | undefined");
}

test "result errors: a jwtVerify error read after the failure guard is a string" {
    try expectNoTypeDiagnostic(
        \\import { jwtVerify } from "zttp:auth";
        \\function shout(s: string): string {
        \\  return s.toUpperCase();
        \\}
        \\function f(token: string): number {
        \\  const r = jwtVerify(token, "secret");
        \\  if (!r.ok) {
        \\    const t = shout(r.error);
        \\  }
        \\  return 0;
        \\}
    );
}

test "result errors: a validateJson error with a nullish fallback is a string" {
    try expectNoTypeDiagnostic(
        \\import { validateJson } from "zttp:validate";
        \\function f(text: string): number {
        \\  const r = validateJson("user", text);
        \\  const reason = r.error ?? "none";
        \\  const s: string = reason;
        \\  return 0;
        \\}
    );
}

test "result errors: a validateJson Result declares unknown errors and an error that may be undefined" {
    try expectOneMismatch(
        \\import { validateJson } from "zttp:validate";
        \\type Nope = { zz: Bytes };
        \\function f(text: string): number { const p: Nope = validateJson("user", text); return 0; }
    , "type '{ ok: boolean; value?: unknown; error?: string | undefined; errors?: unknown }' is not assignable to type '{ zz: Bytes }'");
}

test "result combinator: a mapResult callback annotated number refuses a JSON value" {
    try expectOneArgMismatch(
        \\import { mapResult } from "zttp:result";
        \\import { parseJson } from "zttp:json";
        \\function f(text: string): number {
        \\  const r = mapResult(parseJson(text), (n: number) => n + 1);
        \\  return 0;
        \\}
    , "callback parameter 'n' is 'number', but mapResult passes 'unknown'");
}

test "builtin result: Object.keys of a record is a string array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\type O = { a: number };
        \\function f(o: O): number { const p: Nope = Object.keys(o); return 0; }
    , "type 'string[]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Object.keys of a string is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = Object.keys(s); return 0; }
    , "Object.keys argument 1 must be an object, got 'string'");
}

test "builtin result: Object.values of a record is an unknown array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\type O = { a: number };
        \\function f(o: O): number { const p: Nope = Object.values(o); return 0; }
    , "type 'unknown[]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Object.entries of a record is an array of string and unknown pairs" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\type O = { a: number };
        \\function f(o: O): number { const p: Nope = Object.entries(o); return 0; }
    , "type '[string, unknown][]' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: Object.values of an object literal is not a number array" {
    try expectOneMismatch(
        \\function f(): number { const vs: number[] = Object.values({ a: 1, b: 2 }); return 0; }
    , "type 'unknown[]' is not assignable to type 'number[]'");
}

test "builtin result: Object.values of a string is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const p: Nope = Object.values(s); return 0; }
    , "Object.values argument 1 must be an object, got 'string'");
}

test "builtin result: Object.entries of a string is ZTS203 and adds no result type" {
    try expectOneArgMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(s: string): number { const q: Nope = Object.entries(s); return 0; }
    , "Object.entries argument 1 must be an object, got 'string'");
}

test "builtin result: Array.isArray is boolean" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = Array.isArray(xs); return 0; }
    , "type 'boolean' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: a parameter named JSON keeps its own type" {
    try expectOneMismatch(
        \\type J = { parse: (s: string) => number };
        \\type Nope = { zz: Bytes };
        \\function f(JSON: J): number { const p: Nope = JSON.parse("1"); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "builtin result: a parameter named Array keeps its own type" {
    try expectOneMismatch(
        \\type A = { isArray: (x: number) => string };
        \\type Nope = { zz: Bytes };
        \\function f(Array: A): number { const p: Nope = Array.isArray(1); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a map callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { xs.map((v, i) => { const p: Nope = i; return v; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a filter callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.filter((v, i) => { const p: Nope = i; return true; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a find callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.find((v, i) => { const p: Nope = i; return true; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a findIndex callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.findIndex((v, i) => { const p: Nope = i; return true; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a some callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.some((v, i) => { const p: Nope = i; return true; }); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: both parameters of a toSorted comparator are the element type" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.toSorted((a, b) => { const p: Nope = a; return 0; }); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.toSorted((a, b) => { const p: Nope = b; return 0; }); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: reduce with an initial value is typed by the widened initial value" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { const p: Nope = xs.reduce((acc, v) => acc + v, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: reduce that sums into a number is accepted" {
    try expectNoTypeDiagnostic(
        \\function f(xs: number[]): number { const total: number = xs.reduce((acc, v) => acc + v, 0); return total; }
    );
}

test "callback parameter: the accumulator of a reduce callback is the widened initial value type" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.reduce((acc, v) => { const p: Nope = acc; return acc; }, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the element of a reduce callback is the element type" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.reduce((acc, v) => { const p: Nope = v; return acc; }, 0); return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: the index of a reduce callback is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: string[]): number { xs.reduce((acc, v, i) => { const p: Nope = i; return acc; }, 0); return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: a reduce callback that returns a different type than its accumulator is refused" {
    try expectOneMismatch(
        \\function f(xs: number[]): number { xs.reduce((acc, v) => String(v), 0); return 0; }
    , "reduce callback returns 'string', but its accumulator is 'number'");
}

test "callback parameter: a reduce callback with an annotated accumulator is not refused for its return" {
    try expectNoTypeDiagnostic(
        \\function f(xs: number[]): number { xs.reduce((acc: number | string, v) => String(v), 0); return 0; }
    );
}

test "callback parameter: a reduce callback whose return has no type leaves the accumulator untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[], g: unknown): number { xs.reduce((acc, v) => { const p: Nope = acc; return g; }, 0); return 0; }
    );
}

test "callback parameter: the element of for...of over range is number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { for (const i of range(3)) { const p: Nope = i; } return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: a parameter named range keeps its own type in for...of" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(range: (n: number) => string[]): number { for (const s of range(3)) { const p: Nope = s; } return 0; }
    , "type 'string' is not assignable to type '{ zz: Bytes }'");
}

test "for...of over a tuple of numbers binds the variable to number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { for (const n of [1, 2, 3]) { const p: Nope = n; } return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "for...of over a mixed tuple binds the union of the widened element types" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { for (const s of ["a", 1]) { const p: Nope = s; } return 0; }
    , "type 'string | number' is not assignable to type '{ zz: Bytes }'");
}

test "for...of over a union of an array and a tuple binds the union of the element types" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(u: number[] | [string, string]): number { for (const v of u) { const p: Nope = v; } return 0; }
    , "type 'number | string' is not assignable to type '{ zz: Bytes }'");
}

test "for...of nested over an array of mixed rows binds the inner variable to number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { for (const row of [[1, 2], [3]]) { for (const m of row) { const p: Nope = m; } } return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "for...of over a tuple keeps the published let accumulation clean" {
    try expectNoTypeDiagnostic(
        \\function f(): number { let total = 0; for (const n of [1, 2, 3]) { total = total + n; } return total; }
    );
}

test "for...of over a tuple of numbers refuses a string method on the variable" {
    try expectOneMissingField(
        \\function f(): number { let out = ""; for (const s of [1, 2]) { out = s.toUpperCase(); } return 0; }
    , non_record_member_message, non_record_member_help);
}

/// The one ZTS218 (`non_iterable_loop`) that `source` must report.
fn expectOneNonIterableLoop(source: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.non_iterable_loop, diagnostics[0].kind);
            try testing.expectEqualStrings("for...of iterates only an array, a tuple, or range(n)", diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "for...of over a union with a member that is not an array or tuple is refused with ZTS218" {
    try expectOneNonIterableLoop(
        \\type Nope = { zz: Bytes };
        \\function f(u: number[] | string): number { for (const v of u) { const p: Nope = v; } return 0; }
    );
}

test "array literal binding: a const of numbers is a number array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const ys = [4, 5]; const p: Nope = ys; return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: a let of numbers is a number array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { let ys = [4, 4]; const p: Nope = ys; return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: a const of mixed elements is a tuple of the widened types" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const t = ["a", 1]; const p: Nope = t; return 0; }
    , "type '[string, number]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: an empty literal is an unknown array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const out = []; const p: Nope = out; return 0; }
    , "type 'unknown[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: a literal longer than the inference buffer is a number array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const ys = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34]; const p: Nope = ys; return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: an incompatible first element in a wide annotated array is rejected" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const ys: number[] = [
        \\    "bad", 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0,
        \\  ];
        \\  return ys.length;
        \\}
    , "type '\"bad\" | 0[]' is not assignable to type 'number[]'");
}

test "array literal binding: an incompatible element after the inference buffer is rejected" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const ys: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    "bad",
        \\  ];
        \\  return ys.length;
        \\}
    , "type '0 | \"bad\"[]' is not assignable to type 'number[]'");
}

test "array literal binding: a late empty array does not hide an incompatible prefix" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const ys: number[] = [
        \\    "bad", 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    [],
        \\  ];
        \\  return ys.length;
        \\}
    , "type '\"bad\" | 0 | never[][]' is not assignable to type 'number[]'");
}

test "array literal binding: a late empty object does not hide an incompatible prefix" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const ys: number[] = [
        \\    "bad", 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    {},
        \\  ];
        \\  return ys.length;
        \\}
    , "type '\"bad\" | 0 | {  }[]' is not assignable to type 'number[]'");
}

test "array literal binding: an empty array does not stop a later incompatible element" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const ys: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    [], "bad",
        \\  ];
        \\  return ys.length;
        \\}
    , "type '0 | never[] | \"bad\"[]' is not assignable to type 'number[]'");
}

test "array literal binding: a late spread does not hide an incompatible prefix" {
    try expectOneMismatch(
        \\function f(): number {
        \\  const tail: number[] = [1, 2];
        \\  const ys: number[] = [
        \\    "bad", 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    ...tail,
        \\  ];
        \\  return ys.length;
        \\}
    , "type '\"bad\" | number[]' is not assignable to type 'number[]'");
}

test "array literal binding: an unresolved element does not stop a later incompatible element" {
    try expectOneMismatch(
        \\function g(x) { return x; }
        \\function f(): number {
        \\  const ys: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    g(1), "bad",
        \\  ];
        \\  return ys.length;
        \\}
    , "type 'unknown[]' is not assignable to type 'number[]'");
}

test "array literal binding: a fixed tuple spread preserves tuple shape" {
    try expectNoTypeDiagnostic(
        \\function f(t: [number, boolean]): number {
        \\  const out: [string, number, boolean] = ["a", ...t];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: a wide fixed tuple spread preserves every position" {
    try expectNoTypeDiagnostic(
        \\function f(xs: [
        \\  number, number, number, number, number, number, number, number,
        \\  number, number, number, number, number, number, number, number,
        \\  number, number, number, number, number, number, number, number,
        \\  number, number, number, number, number, number, number, number,
        \\  boolean
        \\]): number {
        \\  const out: [
        \\    number, number, number, number, number, number, number, number,
        \\    number, number, number, number, number, number, number, number,
        \\    number, number, number, number, number, number, number, number,
        \\    number, number, number, number, number, number, number, number,
        \\    boolean
        \\  ] = [...xs];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: a fixed tuple union spread preserves prefix and suffix positions" {
    try expectNoTypeDiagnostic(
        \\function f(xs: [number, boolean] | [string, number]): number {
        \\  const out: [string, number | string, boolean | number, null] = ["prefix", ...xs, null];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: a fixed tuple union spread preserves correlated alternatives" {
    try expectNoTypeDiagnostic(
        \\function f(xs: [number, boolean] | [string, number]): number {
        \\  const out: [number, boolean] | [string, number] = [...xs];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: multiple fixed tuple union spreads preserve their product" {
    try expectNoTypeDiagnostic(
        \\function f(
        \\  left: [number, boolean] | [string, number],
        \\  right: ["x"] | ["y"],
        \\): number {
        \\  const out:
        \\    [number, boolean, "x"] |
        \\    [number, boolean, "y"] |
        \\    [string, number, "x"] |
        \\    [string, number, "y"] = [...left, ...right];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: duplicate fixed spread paths keep one alternative" {
    try expectNoTypeDiagnostic(
        \\function f(
        \\  a1: [0] | [0, 1], b1: [1, 2] | [2],
        \\  a2: [0] | [0, 1], b2: [1, 2] | [2],
        \\  a3: [0] | [0, 1], b3: [1, 2] | [2],
        \\  a4: [0] | [0, 1], b4: [1, 2] | [2],
        \\  a5: [0] | [0, 1], b5: [1, 2] | [2],
        \\  a6: [0] | [0, 1], b6: [1, 2] | [2],
        \\): number {
        \\  const out: unknown[] = [
        \\    ...a1, ...b1, ...a2, ...b2, ...a3, ...b3,
        \\    ...a4, ...b4, ...a5, ...b5, ...a6, ...b6,
        \\  ];
        \\  return out.length;
        \\}
    );
}

test "array literal binding: a fixed tuple union spread refuses an excluded alternative" {
    try expectOneMismatch(
        \\function f(xs: [number, boolean] | [string, number]): number {
        \\  const out: [number, boolean] = [...xs];
        \\  return out.length;
        \\}
    , "type '[number, boolean] | [string, number]' is not assignable to type '[number, boolean]'");
}

test "array literal binding: a variable array spread does not claim fixed tuple length" {
    try expectOneMismatch(
        \\function f(xs: number[]): number {
        \\  const out: [string, number, boolean] = ["a", ...xs];
        \\  return out.length;
        \\}
    , "type '\"a\" | number[]' is not assignable to type '[string, number, boolean]'");
}

test "array literal binding: empty containers, known spread, and unknown target remain accepted" {
    try expectNoTypeDiagnostic(
        \\type Box = { value?: number };
        \\function f(): number {
        \\  const tail: number[] = [1, 2];
        \\  const literal_tail: ("a" | "b")[] = ["a", "b"];
        \\  const sequence_union: number[] | [number, number] = tail;
        \\  const nested_arrays: number[][] = [[], [1, 2]];
        \\  const nested_objects: Box[] = [{}, { value: 1 }];
        \\  const spread: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    ...tail,
        \\  ];
        \\  const literal_spread: ("a" | "b")[] = [...literal_tail];
        \\  const union_spread: number[] = [...sequence_union];
        \\  const unknowns: unknown[] = ["ok", {}, [], ...tail];
        \\  return nested_arrays.length + nested_objects.length + spread.length + literal_spread.length + union_spread.length + unknowns.length;
        \\}
    );
}

test "array literal binding: wide heterogeneous inference propagates allocation failure" {
    const allocator = testing.allocator;
    const source =
        \\function f(): number {
        \\  const spread_tail: [string, number] = ["bad", 0];
        \\  const union_tail: number[] | [number, number] = [1, 2];
        \\  const alternative_tail: [number, boolean] | [string, number] = [1, true];
        \\  const ys = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    "bad",
        \\  ];
        \\  const spread = [0, ...spread_tail];
        \\  const union_spread = [...union_tail];
        \\  const alternative_spread = ["prefix", ...alternative_tail, null];
        \\  return ys.length + spread.length + union_spread.length + alternative_spread.length;
        \\}
    ;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);
    const Run = struct {
        fn analyze(run_allocator: std.mem.Allocator, module: ParsedModule) !void {
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(run_allocator, module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
            });
            defer analysis.deinit();
            try analysis.complete();
        }
    };

    try testing.checkAllAllocationFailures(allocator, Run.analyze, .{parsed});
}

test "array literal binding: valid annotated arrays at and after the inference buffer are accepted" {
    try expectNoTypeDiagnostic(
        \\function f(): number {
        \\  const at_buffer: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\  ];
        \\  const after_buffer: number[] = [
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0, 0, 0, 0, 0, 0, 0, 0,
        \\    0,
        \\  ];
        \\  return at_buffer.length + after_buffer.length;
        \\}
    );
}

test "container mutation widens every member of a wide inferred numeric union" {
    try expectNoTypeDiagnostic(
        \\function f(n: number): number {
        \\  const box = { ys: [
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    16,
        \\  ] };
        \\  box.ys.push(n);
        \\  return box.ys.length;
        \\}
    );
}

test "container write widens every member of a wide inferred numeric union" {
    try expectNoTypeDiagnostic(
        \\function f(n: number): number {
        \\  const box = { ys: [
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    16,
        \\  ] };
        \\  box.ys[0] = n;
        \\  return box.ys.length;
        \\}
    );
}

test "container mutation refuses a string after widening a wide inferred numeric union" {
    try expectOneArgMismatch(
        \\function f(s: string): number {
        \\  const box = { ys: [
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    16,
        \\  ] };
        \\  box.ys.push(s);
        \\  return box.ys.length;
        \\}
    , "argument type does not match parameter type: expected number, got string");
}

test "container mutation keeps an explicit wide literal union strict" {
    try expectOneArgMismatch(
        \\function f(n: number): number {
        \\  const box: { ys: (0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16)[] } = { ys: [
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    16,
        \\  ] };
        \\  box.ys.push(n);
        \\  return box.ys.length;
        \\}
    , "argument type does not match parameter type: expected 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16, got number");
}

test "container mutation keeps inferred numeric widening at sixteen union members" {
    try expectNoTypeDiagnostic(
        \\function f(n: number): number {
        \\  const box = { ys: [
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    0, 1, 2, 3, 4, 5, 6, 7,
        \\    8, 9, 10, 11, 12, 13, 14, 15,
        \\    15,
        \\  ] };
        \\  box.ys.push(n);
        \\  return box.ys.length;
        \\}
    );
}

const wide_nested_record_union_mutation_source =
    \\type Nested = { a: 0 } | { b: 0 };
    \\type Item = {
    \\  kind: number;
    \\  nested: { a: number } | { b: number };
    \\  after: number;
    \\};
    \\function f(u: Nested, item: Item): number {
    \\  const box = { ys: [
    \\    { kind: 0, nested: u, after: 0 },
    \\    { kind: 1, nested: u, after: 1 },
    \\    { kind: 2, nested: u, after: 2 },
    \\    { kind: 3, nested: u, after: 3 },
    \\    { kind: 4, nested: u, after: 4 },
    \\    { kind: 5, nested: u, after: 5 },
    \\    { kind: 6, nested: u, after: 6 },
    \\    { kind: 7, nested: u, after: 7 },
    \\    { kind: 8, nested: u, after: 8 },
    \\    { kind: 9, nested: u, after: 9 },
    \\    { kind: 10, nested: u, after: 10 },
    \\    { kind: 11, nested: u, after: 11 },
    \\    { kind: 12, nested: u, after: 12 },
    \\    { kind: 13, nested: u, after: 13 },
    \\    { kind: 14, nested: u, after: 14 },
    \\    { kind: 15, nested: u, after: 15 },
    \\    { kind: 0, nested: u, after: 0 },
    \\    { kind: 1, nested: u, after: 1 },
    \\    { kind: 2, nested: u, after: 2 },
    \\    { kind: 3, nested: u, after: 3 },
    \\    { kind: 4, nested: u, after: 4 },
    \\    { kind: 5, nested: u, after: 5 },
    \\    { kind: 6, nested: u, after: 6 },
    \\    { kind: 7, nested: u, after: 7 },
    \\    { kind: 8, nested: u, after: 8 },
    \\    { kind: 9, nested: u, after: 9 },
    \\    { kind: 10, nested: u, after: 10 },
    \\    { kind: 11, nested: u, after: 11 },
    \\    { kind: 12, nested: u, after: 12 },
    \\    { kind: 13, nested: u, after: 13 },
    \\    { kind: 14, nested: u, after: 14 },
    \\    { kind: 15, nested: u, after: 15 },
    \\    { kind: 16, nested: u, after: 16 },
    \\  ] };
    \\  box.ys.push(item);
    \\  return box.ys.length;
    \\}
;

test "container mutation snapshots wide unions and record fields before recursive widening" {
    try expectNoTypeDiagnostic(wide_nested_record_union_mutation_source);
}

test "wide recursive write-slot widening propagates allocation failure" {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(
        allocator,
        allocator,
        wide_nested_record_union_mutation_source,
        .compile,
    );
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);
    const Run = struct {
        fn analyze(run_allocator: std.mem.Allocator, module: ParsedModule) !void {
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(run_allocator, module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
            });
            defer analysis.deinit();
            try analysis.complete();
        }
    };

    try testing.checkAllAllocationFailures(allocator, Run.analyze, .{parsed});
}

const wide_container_record_prefix =
    \\type A01 = { kind: "01"; v: number };
    \\type A02 = { kind: "02"; v: number };
    \\type A03 = { kind: "03"; v: number };
    \\type A04 = { kind: "04"; v: number };
    \\type A05 = { kind: "05"; v: number };
    \\type A06 = { kind: "06"; v: number };
    \\type A07 = { kind: "07"; v: number };
    \\type A08 = { kind: "08"; v: number };
    \\type A09 = { kind: "09"; v: number };
    \\type A10 = { kind: "10"; v: number };
    \\type A11 = { kind: "11"; v: number };
    \\type A12 = { kind: "12"; v: number };
    \\type A13 = { kind: "13"; v: number };
    \\type A14 = { kind: "14"; v: number };
    \\type A15 = { kind: "15"; v: number };
    \\type A16 = { kind: "16"; v: number };
;

const wide_container_array_members =
    \\type K01 = { kind: "01" };
    \\type K02 = { kind: "02" };
    \\type K03 = { kind: "03" };
    \\type K04 = { kind: "04" };
    \\type K05 = { kind: "05" };
    \\type K06 = { kind: "06" };
    \\type K07 = { kind: "07" };
    \\type K08 = { kind: "08" };
    \\type K09 = { kind: "09" };
    \\type K10 = { kind: "10" };
    \\type K11 = { kind: "11" };
    \\type K12 = { kind: "12" };
    \\type K13 = { kind: "13" };
    \\type K14 = { kind: "14" };
    \\type K15 = { kind: "15" };
    \\type K16 = { kind: "16" };
    \\type K17 = { kind: "17" };
;

test "container write checks the seventeenth record union member" {
    try expectOneMismatch(wide_container_record_prefix ++ "\n" ++
        \\type A17 = { kind: "17"; v: string };
        \\type U = A01 | A02 | A03 | A04 | A05 | A06 | A07 | A08 |
        \\  A09 | A10 | A11 | A12 | A13 | A14 | A15 | A16 | A17;
        \\function f(x: U, n: number): number { x.v = n; return 0; }
    , "type 'number' is not assignable to type 'string'");
}

test "container mutation checks the seventeenth array union member" {
    try expectOneArgMismatch(wide_container_array_members ++ "\n" ++
        \\type U = (number | K01)[] | (number | K02)[] |
        \\  (number | K03)[] | (number | K04)[] | (number | K05)[] |
        \\  (number | K06)[] | (number | K07)[] | (number | K08)[] |
        \\  (number | K09)[] | (number | K10)[] | (number | K11)[] |
        \\  (number | K12)[] | (number | K13)[] | (number | K14)[] |
        \\  (number | K15)[] | (number | K16)[] | string[];
        \\function f(xs: U, n: number): number { xs.push(n); return 0; }
    , "argument type does not match parameter type: expected string, got number");
}

test "container write accepts every compatible member of a wide union" {
    try expectNoTypeDiagnostic(wide_container_record_prefix ++ "\n" ++
        \\type A17 = { kind: "17"; v: number };
        \\type U = A01 | A02 | A03 | A04 | A05 | A06 | A07 | A08 |
        \\  A09 | A10 | A11 | A12 | A13 | A14 | A15 | A16 | A17;
        \\function f(x: U, n: number): number { x.v = n; return 0; }
    );
}

test "wide container write propagates allocation failure" {
    const allocator = testing.allocator;
    const source = wide_container_record_prefix ++ "\n" ++
        \\type A17 = { kind: "17"; v: number };
        \\type U = A01 | A02 | A03 | A04 | A05 | A06 | A07 | A08 |
        \\  A09 | A10 | A11 | A12 | A13 | A14 | A15 | A16 | A17;
        \\function f(x: U, n: number): number { x.v = n; return 0; }
    ;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const parsed = ParsedModule.fromTypedExisting(view, root, &atoms, &parser.type_store);
    const Run = struct {
        fn analyze(run_allocator: std.mem.Allocator, module: ParsedModule) !void {
            var analysis: ModuleAnalysisSession = .{};
            try analysis.initSoundExtraction(run_allocator, module, .{
                .source_types = .{ .direct = "allocation-test.ts" },
                .strict = false,
            });
            defer analysis.deinit();
            try analysis.complete();
        }
    };

    try testing.checkAllAllocationFailures(allocator, Run.analyze, .{parsed});
}

test "container mutation gives a tuple priority after seventeen array union members" {
    try expectOneMismatch(wide_container_array_members ++ "\n" ++
        \\type U = (number | K01)[] | (number | K02)[] |
        \\  (number | K03)[] | (number | K04)[] | (number | K05)[] |
        \\  (number | K06)[] | (number | K07)[] | (number | K08)[] |
        \\  (number | K09)[] | (number | K10)[] | (number | K11)[] |
        \\  (number | K12)[] | (number | K13)[] | (number | K14)[] |
        \\  (number | K15)[] | (number | K16)[] | (number | K17)[] | [string];
        \\function f(xs: U, n: number): number { xs.push(n); return 0; }
    , "this call changes the length of a tuple, and a tuple type names its length");
}

test "array literal binding: an inferred array of 400 distinct records is accepted" {
    try expectNoTypeDiagnostic(@embedFile("fixtures/typecheck/wide_record_array_400.ts"));
}

test "array literal binding: a module scope const of numbers is a number array" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\const ys = [4, 5];
        \\function f(): number { const p: Nope = ys; return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: a pushed empty literal passes the collect form" {
    try expectNoTypeDiagnostic(
        \\function f(): number { const items = [1, 2]; const out = []; for (const item of items) { out.push(item); } return out.length; }
    );
}

test "array literal binding: a let array takes another array of the same element type" {
    try expectNoTypeDiagnostic(
        \\function f(): number { let zs = [4, 5]; zs = [6, 7]; return zs.length; }
    );
}

test "array literal binding: a literal index read may be undefined" {
    try expectArithCounts(
        \\function f(): number { const ys = [4, 5]; return ys[0] + 1; }
    ,
        0,
        1,
    );
}

test "array literal binding: an annotated array keeps its annotation" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const ys: number[] = [4, 5]; const p: Nope = ys; return 0; }
    , "type 'number[]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: an annotated tuple keeps its annotation" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(): number { const t: [number, number] = [4, 5]; const p: Nope = t; return 0; }
    , "type '[number, number]' is not assignable to type '{ zz: Bytes }'");
}

test "array literal binding: an array literal passed as an argument keeps its literal type" {
    try expectOneArgMismatch(
        \\function g(xs: string[]): number { return xs.length; }
        \\function f(): number { return g([4, 5]); }
    , "argument type does not match parameter type: expected string[], got [4, 5]");
}

test "untyped builtin results: the length of Object.values is a number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\type O = { a: number };
        \\function f(o: O): number { const p: Nope = Object.values(o).length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "untyped builtin results: arithmetic on the length of Object.values is clean" {
    try expectNoTypeDiagnostic(
        \\type O = { a: number };
        \\function f(o: O): number { return Object.values(o).length - 1; }
    );
}

test "untyped builtin results: length of a union of a string and a string array is a number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(u: string | string[]): number { const p: Nope = u.length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "untyped builtin results: length of a union of a string and a tuple is a number" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(u: string | [number, number]): number { const p: Nope = u.length; return 0; }
    , "type 'number' is not assignable to type '{ zz: Bytes }'");
}

test "untyped builtin results: arithmetic on the length of a union of a string and a string array is clean" {
    try expectNoTypeDiagnostic(
        \\function f(u: string | string[]): number { return u.length - 1; }
    );
}

test "untyped builtin results: slice of a union of a string and a string array is the union of both results" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(u: string | string[]): number { const p: Nope = u.slice(1); return 0; }
    , "type 'string | string[]' is not assignable to type '{ zz: Bytes }'");
}

test "untyped builtin results: a method call on a union of arrays that depends on a callback stays untyped" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function f(u: number[] | string[]): number { const p: Nope = u.map((x) => x); return 0; }
    );
}

test "untyped builtin results: a method that one union member lacks refuses a call on the slice result" {
    try expectOneMissingField(
        \\function f(x: string | string[]): string { return x.slice(1).trim(); }
    , non_record_member_message, non_record_member_help);
}

test "untyped builtin results: a method that every union member has stays clean after the slice" {
    try expectNoTypeDiagnostic(
        \\function f(x: string | string[]): number { return x.slice(1).length; }
    );
}

test "callback parameter: an annotated index parameter keeps its annotation" {
    try expectOneMismatch(
        \\type Nope = { zz: Bytes };
        \\function f(xs: number[]): number { xs.map((v: number, i: number | string) => { const p: Nope = i; return v; }); return 0; }
    , "type 'number | string' is not assignable to type '{ zz: Bytes }'");
}

test "callback parameter: a named function passed to map is unchanged" {
    try expectNoTypeDiagnostic(
        \\type Nope = { zz: Bytes };
        \\function g(v, i) { const p: Nope = i; return v; }
        \\function f(xs: number[]): number { xs.map(g); return 0; }
    );
}

/// `source` must report exactly one ZTS203 (`arg_type_mismatch`) with `message`.
fn expectOneArgMismatch(source: []const u8, comptime message: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.arg_type_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "callback acceptance: an annotated map parameter that refuses the element is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): number { [1, 2].map((s: string) => s.toUpperCase()); return 0; }
    , "callback parameter 's' is 'string', but map passes 'number'");
}

test "callback acceptance: a named map callback that refuses the element is ZTS203" {
    try expectOneArgMismatch(
        \\function up(s: string): string { return s.toUpperCase(); }
        \\function f(): number { [1, 2].map(up); return 0; }
    , "callback parameter '#1' is 'string', but map passes 'number'");
}

test "callback acceptance: an annotated filter parameter that refuses the element is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): number { [1, 2].filter((s: string) => s === "a"); return 0; }
    , "callback parameter 's' is 'string', but filter passes 'number'");
}

test "callback acceptance: a named predicate whose parameter accepts the element is accepted" {
    try expectNoTypeDiagnostic(
        \\function big(n: number): boolean { return n > 1; }
        \\function f(): number { [1, 2].filter(big); return 0; }
    );
}

test "callback acceptance: a union receiver passes the union of the element types" {
    try expectOneArgMismatch(
        \\function f(xs: number[] | string[]): number { xs.map((s: string) => s); return 0; }
    , "callback parameter 's' is 'string', but map passes 'number | string'");
}

test "callback acceptance: an annotated index parameter that refuses number is ZTS203" {
    try expectOneArgMismatch(
        \\function f(xs: number[]): number { xs.map((v: number, i: string) => v); return 0; }
    , "callback parameter 'i' is 'string', but map passes 'number'");
}

test "callback acceptance: a reduce accumulator that refuses the seed is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): number { [1, 2].reduce((acc: string, n: number) => acc, 0); return 0; }
    , "callback parameter 'acc' is 'string', but reduce passes 'number'");
}

test "callback acceptance: a reduce accumulator that accepts the seed is accepted" {
    try expectNoTypeDiagnostic(
        \\function f(): number { return [1, 2].reduce((acc: number, n: number) => acc + n, 0); }
    );
}

test "callback acceptance: a toSorted comparator parameter that refuses the element is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): number { [1, 2].toSorted((a: string, b: string) => 0); return 0; }
    , "callback parameter 'a' is 'string', but toSorted passes 'number'");
}

test "callback acceptance: an unannotated map callback is accepted" {
    try expectNoTypeDiagnostic(
        \\function f(): number { [1, 2].map((v) => v + 1); return 0; }
    );
}

test "callback acceptance: a module export passed to map is checked against the element" {
    try expectOneArgMismatch(
        \\import { sha256 } from "zttp:crypto";
        \\function f(): number { [1, 2].map(sha256); return 0; }
    , "callback parameter '#1' is 'string', but map passes 'number'");
}

test "callback acceptance: a named function passed to a record method that takes a no-parameter callback keeps the arity refusal" {
    try expectOneArgMismatch(
        \\type Api = { run: (cb: () => number) => number };
        \\function g(n: number): number { return n; }
        \\function f(api: Api): number { return api.run(g); }
    , "argument type does not match parameter type: expected () => number, got (: number) => number");
}

test "result shape: an andThen callback declared to return unknown is ZTS203" {
    try expectOneArgMismatch(
        \\import { ok, andThen } from "zttp:result";
        \\function g(n: number): unknown { return n; }
        \\function f(): number { const r = andThen(ok(1), g); return 0; }
    , "andThen callback must return a Result, got 'unknown'");
}

// ---------------------------------------------------------------------------
// Response init: the runtime reads `status` and sends no other member
// ---------------------------------------------------------------------------

/// `source` must report exactly one ZTS203 with `message` at `line` and `column`.
fn expectOneArgMismatchAt(source: []const u8, comptime message: []const u8, comptime line: u32, comptime column: u32) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.arg_type_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
            const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(line, location.line);
            try testing.expectEqual(column, location.column);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "response init: a headers member is accepted on every helper" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response { return Response.json({ ok: true }, { status: 201, headers: { a: "b" } }); }
        \\function b(req: Request): Response { return Response.text("x", { headers: { "cache-control": "no-store" } }); }
        \\function c(req: Request): Response { return Response.html("<p>x</p>", { status: 200, headers: { a: "b" } }); }
        \\function d(req: Request): Response { return Response.rawJson("{}", { status: 200, headers: { a: "b" } }); }
    );
}

test "response init: a member that is not status is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.text("x", { status: 201, statusText: "Made" }); }
    , "Response.text does not support the init member 'statusText'");
}

test "response init: a quoted member name is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.text("x", { "Content-Type": "text/html" }); }
    , "Response.text does not support the init member 'Content-Type'");
}

test "response init: a headers member of a named init record is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const init = { status: 201, headers: { "cache-control": "no-store" } };
        \\  return Response.text("x", init);
        \\}
    );
}

test "response init: a named init record is shared by two helpers" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response {
        \\  const init = { headers: { "cache-control": "no-store" } };
        \\  return Response.text("a", init);
        \\}
        \\function b(req: Request): Response {
        \\  const init = { headers: { "cache-control": "no-store" } };
        \\  return Response.json({ b: true }, init);
        \\}
    );
}

test "response init: a helper function that returns an init is accepted" {
    try expectNoTypeDiagnostic(
        \\function noStore() { return { headers: { "cache-control": "no-store" } }; }
        \\function handler(req: Request): Response { return Response.text("x", noStore()); }
    );
}

test "response init: a headers member of a spread operand is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const base = { headers: { a: "b" } };
        \\  return Response.json({ ok: true }, { ...base, status: 201 });
        \\}
    );
}

test "response init: a headers member of a declared parameter type is accepted" {
    try expectNoTypeDiagnostic(
        \\function reply(init: { status: number; headers: { a: string } }): Response { return Response.text("x", init); }
    );
}

test "response init: an optional headers member of a declared type is accepted" {
    try expectNoTypeDiagnostic(
        \\function reply(init: { headers?: { a: string } }): Response { return Response.text("x", init); }
    );
}

test "response init: a headers member of a named record type is accepted" {
    try expectNoTypeDiagnostic(
        \\type Init = { status: number; headers: { a: string } };
        \\function reply(init: Init): Response { return Response.text("x", init); }
    );
}

test "response init: a headers member of one branch of a conditional init is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", req.method === "GET" ? { status: 200 } : { status: 404, headers: { a: "b" } });
        \\}
    );
}

test "response init: a headers member behind an optional call is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response { return Response?.text("x", { headers: { a: "b" } }); }
    );
}

test "response init: a headers member behind a string literal key is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response { return Response["text"]("x", { headers: { a: "b" } }); }
    );
}

test "response init: a header value of string type is accepted" {
    try expectNoTypeDiagnostic(
        \\function reply(name: string): Response { return Response.text("x", { headers: { "x-service": name } }); }
    );
}

test "response init: a headers member that is not a record is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: 5 }); }
    , "Response.text init member 'headers' must be a record of string members, got 'number'", 1, 81);
}

test "response init: a headers member of a Dict type is ZTS203" {
    try expectOneArgMismatchAt(
        \\function reply(h: Dict<string, string>): Response { return Response.text("x", { headers: h }); }
    , "Response.text init member 'headers' cannot be a Dict, because its names are unknown at check time", 1, 90);
}

test "response init: a headers member of an unresolved type is ZTS203" {
    try expectOneArgMismatchAt(
        \\function reply(h: unknown): Response { return Response.text("x", { headers: h }); }
    , "Response.text init member 'headers' has a type that the checker cannot resolve", 1, 77);
}

test "response init: an optional header member is ZTS203" {
    try expectOneArgMismatchAt(
        \\function reply(h: { a?: string }): Response { return Response.text("x", { headers: h }); }
    , "Response.text header 'a' must be a required string member, not optional", 1, 84);
}

test "response init: a header value that is not a string is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: { "x-count": 1 } }); }
    , "Response.text header 'x-count' must be a string, got 'number'", 1, 94);
}

test "response init: a header value that may be undefined is ZTS203" {
    try expectOneArgMismatchAt(
        \\function reply(name: string | undefined): Response { return Response.text("x", { headers: { "x-service": name } }); }
    , "Response.text header 'x-service' must be a string, got 'string | undefined'", 1, 106);
}

test "response init: a header member of a declared type that is not a string is ZTS203" {
    try expectOneArgMismatchAt(
        \\function reply(h: { a: number }): Response { return Response.text("x", { headers: h }); }
    , "Response.text header 'a' must be a string, got 'number'", 1, 83);
}

test "response init: a header name that is not an HTTP token is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: { "bad name": "b" } }); }
    , "Response.text header name 'bad name' is not an HTTP token", 1, 83);
}

test "response init: a reserved header name is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: { "Content-Type": "text/html" } }); }
    , "Response.text header 'Content-Type' is set by the response helper or the server", 1, 83);
}

test "response init: a reserved header name of a typed value is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const h = { "x-zttp-proof-cache": "hit" };
        \\  return Response.text("x", { headers: h });
        \\}
    , "Response.text header 'x-zttp-proof-cache' is set by the response helper or the server", 3, 40);
}

test "response init: two header names that differ only in case are ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: { "X-A": "1", "x-a": "2" } }); }
    , "Response.text header names 'X-A' and 'x-a' differ only in case", 1, 95);
}

test "response init: a header value with a line break is ZTS203" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { return Response.text("x", { headers: { "x-a": "b\r\nx-b: c" } }); }
    , "Response.text header 'x-a' has a value with a CR, LF, or NUL", 1, 90);
}

test "response init: a spread binding is not a header name" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const mode = { foo: "one" };
        \\  return Response.text("x", { headers: { ...mode, mode: "two" } });
        \\}
    );
}

test "response init: a spread header collides with another spelling" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const base = { "X-Mode": "one" };
        \\  return Response.text("x", { headers: { ...base, "x-mode": "two" } });
        \\}
    , "Response.text header names 'X-Mode' and 'x-mode' differ only in case", 3, 51);
}

test "response init: a spread status must be in range" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { ...{ status: 700 }, headers: { mode: "two" } });
        \\}
    , "status must be an integer from 100 to 599", 2, 44);
}

test "response init: a nested spread preserves a named status" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const init = { status: 700 };
        \\  return Response.text("x", { ...{ ...init, headers: { mode: "two" } }, headers: { a: "b" } });
        \\}
    , "status must be an integer from 100 to 599", 2, 26);
}

test "response init: a later status replaces a spread status" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { ...{ status: 700 }, status: 200 });
        \\}
    );
}

test "response init: a spread header cannot contain CR" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { headers: { ...{ "x-tag": "one\rtwo" }, mode: "two" } });
        \\}
    , "Response.text header 'x-tag' has a value with a CR, LF, or NUL", 2, 56);
}

test "response init: a spread header cannot contain LF" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { headers: { ...{ "x-tag": "one\ntwo" }, mode: "two" } });
        \\}
    , "Response.text header 'x-tag' has a value with a CR, LF, or NUL", 2, 56);
}

test "response init: a spread header cannot contain NUL" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { headers: { ...{ "x-tag": "one\0two" }, mode: "two" } });
        \\}
    , "Response.text header 'x-tag' has a value with a CR, LF, or NUL", 2, 56);
}

test "response init: a later header replaces the same spread key" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  return Response.text("x", { headers: { ...{ mode: "one\ntwo" }, mode: "two" } });
        \\}
    );
}

test "response init: an init spread preserves literal headers" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const init = { headers: { mode: "one\ntwo" } };
        \\  return Response.text("x", { ...init, status: 201 });
        \\}
    , "Response.text header 'mode' has a value with a CR, LF, or NUL", 2, 35);
}

test "response init: a named headers record supplied by an init spread keeps its literal values" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const headers = { mode: "one\ntwo" };
        \\  const init = { headers: headers };
        \\  return Response.text("x", { ...init, status: 200 });
        \\}
    , "Response.text header 'mode' has a value with a CR, LF, or NUL", 2, 27);
}

test "response init: a nested spread takes the last value of an exact header key" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const base = { mode: "a\nb" };
        \\  const newer = { ...base, mode: "x" };
        \\  return Response.text("x", { headers: { ...newer, tag: "t" } });
        \\}
    );
}

test "response init: an overridden header still supplies the first collision spelling" {
    try expectOneArgMismatchAt(
        \\export function handler(req: Request): Response {
        \\    const base = { "X-Mode": 1, "x-mode": "two", "X-MODE": "also", a: "a", b: "b", c: "c", d: "d", e: "e", f: "f" };
        \\    const headers = { ...base, "X-Mode": "three" };
        \\    return Response.text("x", { headers: headers });
        \\}
    , "Response.text header names 'X-Mode' and 'x-mode' differ only in case", 4, 42);
}

test "response init: a conditional spread can collide with a header" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const base = req.method === "GET" ? { "X-Mode": "test" } : { a: "a" };
        \\  return Response.text("x", { headers: { ...base, "x-mode": "test" } });
        \\}
    , "Response.text header names 'X-Mode' and 'x-mode' differ only in case", 3, 51);
}

test "response init: a spread init only reports a reserved header once" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const base = { headers: { connection: "wrong" } };
        \\  return Response.text("x", { ...base, status: 200 });
        \\}
    , "Response.text header 'connection' is set by the response helper or the server", 3, 34);
}

test "response init: a later headers record replaces a spread headers record" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const base = { headers: { connection: "wrong" } };
        \\  return Response.text("x", { ...base, headers: { mode: "t" } });
        \\}
    );
}

test "response init: a named init retains a spread status" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { const init = { ...{ status: 700 }, headers: { a: "b" } }; return Response.text("x", init); }
    , "status must be an integer from 100 to 599", 1, 72);
}

test "response init: a named headers record retains a spread literal" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { const h = { ...{ a: "x\ny" }, b: "b" }; return Response.text("x", { headers: h }); }
    , "Response.text header 'a' has a value with a CR, LF, or NUL", 1, 64);
}

test "response init: a write to a spread source replaces its initial status" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response { const init = { status: 700 }; init.status = 201; return Response.text("x", { ...init, headers: { foo: "ok" } }); }
    );
}

test "response init: a write through an alias replaces the initial header value" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response { const base = { foo: "bad\nvalue" }; const h = base; h.foo = "ok"; return Response.text("x", { headers: { ...base, bar: "ok" } }); }
    );
}

test "response init: a write through an alias leaves other headers intact" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response { const base = { foo: "ok", tag: "bad\nvalue" }; const h = base; h.foo = "good"; return Response.text("x", { headers: { ...base, bar: "ok" } }); }
    , "Response.text header 'tag' has a value with a CR, LF, or NUL", 1, 75);
}

test "response init: a nested write replaces a header in a spread init" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const init = { headers: { foo: "bad\nvalue" } };
        \\  init.headers.foo = "ok";
        \\  return Response.text("x", { ...init, status: 201 });
        \\}
    );
}

test "response init: a nested write replaces a header in a named init" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const init = { headers: { foo: "bad\nvalue" } };
        \\  init.headers.foo = "ok";
        \\  return Response.text("x", init);
        \\}
    );
}

test "response init: a nested write leaves sibling values checked" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const init = { headers: { foo: "bad\nvalue", tag: "bad\ntag" } };
        \\  init.headers.foo = "ok";
        \\  return Response.text("x", init);
        \\}
    , "Response.text header 'tag' has a value with a CR, LF, or NUL", 2, 53);
}

test "response init: writing the source does not replace a copied status" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const base = { status: 700 };
        \\  const init = { ...base, headers: { foo: "ok" } };
        \\  base.status = 201;
        \\  return Response.text("x", init);
        \\}
    , "status must be an integer from 100 to 599", 2, 26);
}

test "response init: writing the source does not replace a copied header" {
    try expectOneArgMismatchAt(
        \\function handler(req: Request): Response {
        \\  const h = { foo: "bad\nvalue" };
        \\  const base = { ...h, a: "good" };
        \\  h.foo = "ok";
        \\  return Response.text("x", { headers: base });
        \\}
    , "Response.text header 'foo' has a value with a CR, LF, or NUL", 2, 20);
}

test "response init: each unsupported member of an init literal gets a diagnostic" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 2), diagnostics.len);
            try testing.expectEqualStrings("Response.text does not support the init member 'cookie'", diagnostics[0].message);
            try testing.expectEqualStrings("Response.text does not support the init member 'statusText'", diagnostics[1].message);
        }
    };
    try withSession(testing.allocator,
        \\function handler(req: Request): Response { return Response.text("x", { status: 201, cookie: "a=b", statusText: "Made" }); }
    , Probe.run);
}

test "response init: a status member alone is accepted on every helper" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response { return Response.json({ ok: true }, { status: 201 }); }
        \\function b(req: Request): Response { return Response.text("x", { status: 202 }); }
        \\function c(req: Request): Response { return Response.html("<p>x</p>", { status: 203 }); }
        \\function d(req: Request): Response { return Response.rawJson("{}", { status: 204 }); }
    );
}

test "response init: a named init record that holds only status is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const init = { status: 404 };
        \\  return Response.json({ error: "not found" }, init);
        \\}
    );
}

test "response init: a redirect status number is accepted" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response { return Response.redirect("/next", 301); }
    );
}

// The runtime reads an init only when it is a record, reads `status` only when
// it is a number, and reads the second argument of `redirect` only when it is
// a number. It sends the default status for every other value.

test "response init: a status number where the init belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.text("x", 404); }
    , "Response.text init must be a record, got 'number'");
}

test "response init: a number-typed parameter where the init belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function reply(code: number): Response { return Response.json({ ok: true }, code); }
    , "Response.json init must be a record, got 'number'");
}

test "response init: a string where the init belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html("<p>x</p>", "404"); }
    , "Response.html init must be a record, got 'string'");
}

test "response init: a null where the init belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.rawJson("{}", null); }
    , "Response.rawJson init must be a record, got 'null'");
}

test "response init: a number in one member of a union init is ZTS203" {
    try expectOneArgMismatch(
        \\function reply(init: number | { status: number }): Response { return Response.text("x", init); }
    , "Response.text init must be a record, got 'number'");
}

test "response init: a string status in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.json({ ok: true }, { status: "201" }); }
    , "Response.json init member 'status' must be a number, got 'string'");
}

test "response init: a string-typed status in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function reply(code: string): Response { return Response.text("x", { status: code }); }
    , "Response.text init member 'status' must be a number, got 'string'");
}

test "response init: a null status in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html("<p>x</p>", { status: null }); }
    , "Response.html init member 'status' must be a number, got 'null'");
}

test "response init: a status that is a number or a string is ZTS203" {
    try expectOneArgMismatch(
        \\function reply(code: number | string): Response { return Response.rawJson("{}", { status: code }); }
    , "Response.rawJson init member 'status' must be a number, got 'string'");
}

test "response init: a string status in a named init record is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  const init = { status: "201" };
        \\  return Response.json({ ok: true }, init);
        \\}
    , "Response.json init member 'status' must be a number, got 'string'");
}

test "response init: a string status in a declared parameter type is ZTS203" {
    try expectOneArgMismatch(
        \\function reply(init: { status: string }): Response { return Response.text("x", init); }
    , "Response.text init member 'status' must be a number, got 'string'");
}

test "response init: a string status in a spread operand is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  const base = { status: "201" };
        \\  return Response.json({ ok: true }, { ...base });
        \\}
    , "Response.json init member 'status' must be a number, got 'string'");
}

test "response init: an init record where the redirect status belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.redirect("/next", { status: 301 }); }
    , "Response.redirect status must be a number, got '{ status: 301 }'");
}

test "response init: a string where the redirect status belongs is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.redirect("/next", "301"); }
    , "Response.redirect status must be a number, got 'string'");
}

test "response init: a string-typed redirect status behind a string literal key is ZTS203" {
    try expectOneArgMismatch(
        \\function go(code: string): Response { return Response["redirect"]("/next", code); }
    , "Response.redirect status must be a number, got 'string'");
}

test "response init: a status from a number-typed value is accepted" {
    try expectNoTypeDiagnostic(
        \\function a(code: number): Response { return Response.json({ ok: true }, { status: code }); }
        \\function b(req: Request): Response { return Response.text("x", { status: req.method === "GET" ? 200 : 405 }); }
        \\function c(code: number | undefined): Response { return Response.html("<p>x</p>", { status: code }); }
        \\function d(init: { status?: number }): Response { return Response.rawJson("{}", init); }
    );
}

test "response init: an init or a status of an unknown type is accepted" {
    try expectNoTypeDiagnostic(
        \\function a(init: unknown): Response { return Response.text("x", init); }
        \\function b(code: unknown): Response { return Response.text("x", { status: code }); }
        \\function c(code: unknown): Response { return Response.redirect("/next", code); }
    );
}

test "response init: an omitted init is accepted" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response { return Response.text("x"); }
        \\function b(req: Request): Response { return Response.text("x", undefined); }
        \\function c(init: { status: number } | undefined): Response { return Response.json({ ok: true }, init); }
    );
}

test "response init: a redirect with no status or a number-typed status is accepted" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response { return Response.redirect("/next"); }
        \\function b(code: number): Response { return Response.redirect("/next", code); }
        \\function c(req: Request): Response { return Response.redirect("/next", req.method === "GET" ? 302 : 303); }
    );
}

test "response init: a shadowed Response is a different value" {
    try expectNoTypeDiagnostic(
        \\function echoBody(body: string, init: { headers: { a: string } }): string { return body; }
        \\function f(): string {
        \\  const Response = { text: echoBody };
        \\  return Response.text("x", { headers: { a: "b" } });
        \\}
    );
}

// ---------------------------------------------------------------------------
// Response constructor: `Response?.json` and `Response["json"]` call it too
// ---------------------------------------------------------------------------

/// `source` must report exactly one ZTS213 (`unencodable_json_payload`) with `message`.
fn expectOneUnencodablePayload(source: []const u8, comptime message: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.unencodable_json_payload, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "response constructor: a Bytes payload behind an optional call is ZTS213" {
    try expectOneUnencodablePayload(
        \\function handler(req: Request): Response { return Response?.json({ raw: requestBody(req) }); }
    , "Response.json cannot encode this payload: Bytes is not a JSON value");
}

test "response constructor: a Bytes payload behind a string literal key is ZTS213" {
    try expectOneUnencodablePayload(
        \\function handler(req: Request): Response { return Response["json"]({ raw: requestBody(req) }); }
    , "Response.json cannot encode this payload: Bytes is not a JSON value");
}

test "response constructor: an optional call has the Response type" {
    try expectOneMismatch(
        \\function f(): string { const s: string = Response?.text("x"); return s; }
    , "type 'Response' is not assignable to type 'string'");
}

test "response constructor: a call through a string literal key has the Response type" {
    try expectOneMismatch(
        \\function f(): string { const s: string = Response["text"]("x"); return s; }
    , "type 'Response' is not assignable to type 'string'");
}

// ---------------------------------------------------------------------------
// Module-state writers across a file import
// ---------------------------------------------------------------------------

/// How the importing module of `analyzeAcrossFile` learns about its dependency.
const DependencyView = enum {
    /// The dependency's export rows carry the verifier writes of its module.
    with_writes,
    /// The dependency's export rows are built without any verifier write.
    without_writes,
    /// The importing module gets a blocked result for every file import.
    blocked,
};

/// One diagnostic row of a helper capsule, owned.
const HelperRow = struct {
    function: []const u8,
    spec: []const u8,
    suggestion: []const u8,
};

fn freeHelperRows(allocator: std.mem.Allocator, rows: []HelperRow) void {
    for (rows) |row| {
        allocator.free(row.function);
        allocator.free(row.spec);
        allocator.free(row.suggestion);
    }
    allocator.free(rows);
}

/// Analyze `dependency` as `./b.ts` with the verifier on, take its export
/// rows, and discharge the helper capsules of `entry`, which imports it.
/// Returns the failing-capsule rows of the entry helpers in source order.
fn analyzeAcrossFile(
    allocator: std.mem.Allocator,
    dependency: []const u8,
    entry: []const u8,
    view: DependencyView,
) ![]HelperRow {
    var table = try analyzeAcrossFileCapsules(allocator, dependency, entry, view, null);
    defer table.deinit(allocator);

    var rows: std.ArrayList(HelperRow) = .empty;
    errdefer {
        for (rows.items) |row| {
            allocator.free(row.function);
            allocator.free(row.spec);
            allocator.free(row.suggestion);
        }
        rows.deinit(allocator);
    }
    for (table.capsules.items) |capsule| {
        for (capsule.diagnostics.items) |diagnostic| {
            const function = try allocator.dupe(u8, capsule.name);
            errdefer allocator.free(function);
            const spec = try allocator.dupe(u8, diagnostic.spec_name);
            errdefer allocator.free(spec);
            const suggestion = try allocator.dupe(u8, diagnostic.suggestion orelse "");
            errdefer allocator.free(suggestion);
            try rows.append(allocator, .{ .function = function, .spec = spec, .suggestion = suggestion });
        }
    }
    return rows.toOwnedSlice(allocator);
}

fn analyzeAcrossFileCapsules(
    allocator: std.mem.Allocator,
    dependency: []const u8,
    entry: []const u8,
    view: DependencyView,
    comptime typed_imports: ?[]const []const u8,
) !function_specs_mod.CapsuleTable {
    const strict = typed_imports != null;
    var dep_frontend: source_frontend_mod.DirectCheckSource = undefined;
    try dep_frontend.initCompileInPlace(allocator, allocator, dependency, "b.ts");
    defer dep_frontend.deinit();
    const dep_accepted = dep_frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var dep_parsed = if (strict)
        ParsedModule.fromAdmittedParser(&dep_frontend.parser, dep_accepted.root, dep_accepted.atoms, "b.ts")
    else
        ParsedModule.fromTypedExisting(
            dep_accepted.ir_view,
            dep_accepted.root,
            dep_accepted.atoms,
            dep_accepted.type_store,
        );
    if (strict) dep_parsed.scopes = &dep_frontend.parser.scopes;
    var dep: ModuleAnalysisSession = .{};
    try dep.initFull(allocator, dep_parsed, .{
        .source_types = .{ .direct = "b.ts" },
        .strict = strict,
        .select_verifier = true,
        .allow_raw_exported_boundary = true,
    });
    defer dep.deinit();
    try dep.complete();
    if (strict) try expectCleanHelperResolution(&dep);
    _ = try dep.runModuleVerifier(.{ .module_facts = if (strict) try dep.facts() else null });
    var write_nodes: std.ArrayList(NodeIndex) = .empty;
    defer write_nodes.deinit(allocator);
    const checked = dep.checkedModule() orelse return error.TestUnexpectedResult;
    for (checked.verifierDiagnostics()) |diagnostic| {
        if (diagnostic.kind != .module_scope_mutation) continue;
        try write_nodes.append(allocator, diagnostic.node);
    }
    if (view == .with_writes) try dep.setStateWriteNodes(write_nodes.items);
    dep.extraction_opts.capture_export_effects = true;
    var dep_contract = try dep.extractContract("b.ts");
    defer dep_contract.deinit(allocator);
    var exports = dep.takeExportEffects() orelse return error.ExportEffectsMissing;
    defer exports.deinit(allocator);

    var entry_frontend: source_frontend_mod.DirectCheckSource = undefined;
    try entry_frontend.initCompileInPlace(allocator, allocator, entry, "handler.ts");
    defer entry_frontend.deinit();
    const entry_accepted = entry_frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var signature_rows: [if (typed_imports) |names| names.len else 0]import_signatures_mod.FileImportSignatures.Row = undefined;
    var file_signatures: import_signatures_mod.FileImportSignatures = undefined;
    if (typed_imports) |names| {
        const dep_resolved = try dep.resolvedForReport();
        const checker = if (dep_resolved.type_checker) |*typed| typed else return error.TestUnexpectedResult;
        for (names, &signature_rows) |name, *row| {
            row.* = .{
                .specifier = "./b.ts",
                .imported = name,
                .sig = checker.env.getSourceFnSigByName(name) orelse return error.TestUnexpectedResult,
            };
        }
        file_signatures = .{ .source = checker.env.pool, .rows = &signature_rows };
    }
    var entry_parsed = if (strict)
        ParsedModule.fromAdmittedParser(&entry_frontend.parser, entry_accepted.root, entry_accepted.atoms, "handler.ts")
    else
        ParsedModule.fromTypedExisting(
            entry_accepted.ir_view,
            entry_accepted.root,
            entry_accepted.atoms,
            entry_accepted.type_store,
        );
    if (strict) entry_parsed.scopes = &entry_frontend.parser.scopes;
    var session: ModuleAnalysisSession = .{};
    try session.initFull(allocator, entry_parsed, .{
        .source_types = .{ .direct = "handler.ts" },
        .strict = strict,
        .allow_raw_exported_boundary = true,
        .file_import_signatures = if (strict) &file_signatures else null,
    });
    defer session.deinit();
    try session.complete();
    if (strict) try expectCleanHelperResolution(&session);
    var imported: std.ArrayList(ImportedEffect) = .empty;
    defer imported.deinit(allocator);
    for ((try session.facts()).imports.items) |record| {
        const effect: ExportEffect = if (view == .blocked) .blocked else exports.lookup(record.imported_name);
        try imported.append(allocator, .{ .slot = record.slot, .effect = effect });
    }
    try session.setImportedEffects(imported.items);
    return session.dischargeHelperCapsules(.{});
}

/// The export row that `source` gives the export `name`, with the verifier
/// writes of the module, or an error when it is not a callable.
fn exportRowForTest(allocator: std.mem.Allocator, source: []const u8, name: []const u8) !effect_inference.EffectRow {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, "b.ts");
    defer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var dep: ModuleAnalysisSession = .{};
    try dep.initFull(allocator, ParsedModule.fromTypedExisting(
        accepted.ir_view,
        accepted.root,
        accepted.atoms,
        accepted.type_store,
    ), .{
        .source_types = .{ .direct = "b.ts" },
        .strict = false,
        .select_verifier = true,
        .allow_raw_exported_boundary = true,
    });
    defer dep.deinit();
    try dep.complete();
    _ = try dep.runModuleVerifier(.{});
    var write_nodes: std.ArrayList(NodeIndex) = .empty;
    defer write_nodes.deinit(allocator);
    const checked = dep.checkedModule() orelse return error.TestUnexpectedResult;
    for (checked.verifierDiagnostics()) |diagnostic| {
        if (diagnostic.kind != .module_scope_mutation) continue;
        try write_nodes.append(allocator, diagnostic.node);
    }
    try dep.setStateWriteNodes(write_nodes.items);
    dep.extraction_opts.capture_export_effects = true;
    var contract = try dep.extractContract("b.ts");
    defer contract.deinit(allocator);
    var exports = dep.takeExportEffects() orelse return error.ExportEffectsMissing;
    defer exports.deinit(allocator);
    return switch (exports.lookup(name)) {
        .callable => |row| row,
        .data, .blocked => error.CallableExportExpected,
    };
}

const counter_dependency =
    \\let count = 0;
    \\
    \\export function bump(): number {
    \\  count = count + 1;
    \\  return count;
    \\}
    \\
    \\export function peek(): number {
    \\  return 1;
    \\}
    \\
    \\export function relay(): number {
    \\  return bump();
    \\}
;

test "an export row carries writes_module_state for a function that reaches a module write" {
    const allocator = testing.allocator;
    try testing.expect((try exportRowForTest(allocator, counter_dependency, "bump")).writes_module_state);
    try testing.expect((try exportRowForTest(allocator, counter_dependency, "relay")).writes_module_state);
    try testing.expect(!(try exportRowForTest(allocator, counter_dependency, "peek")).writes_module_state);
}

test "an export row carries writes_module_state for a holder whose user writes" {
    const allocator = testing.allocator;
    const holder =
        \\let count = 0;
        \\
        \\function bump(): number {
        \\  count = count + 1;
        \\  return count;
        \\}
        \\
        \\export const api = { bump: bump };
    ;
    try testing.expect((try exportRowForTest(allocator, holder, "api")).writes_module_state);
}

test "an export row of a holder with no write keeps writes_module_state clear" {
    const allocator = testing.allocator;
    const holder =
        \\let count = 0;
        \\
        \\function peek(): number {
        \\  return count;
        \\}
        \\
        \\export const api = { peek: peek };
    ;
    try testing.expect(!(try exportRowForTest(allocator, holder, "api")).writes_module_state);
}

const read_only_tally_prefix =
    \\import { bump, peek, relay } from "./b.ts";
    \\
;

test "a read_only helper that calls an imported module writer fails with the import named" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function tally(): Proof<number, "read_only"> {
        \\  return bump();
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("tally", rows[0].function);
    try testing.expectEqualStrings("read_only", rows[0].spec);
    try testing.expectEqualStrings(
        "`tally` reaches `bump` from `./b.ts`, which writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching `bump`.",
        rows[0].suggestion,
    );
}

test "a read_only helper that reaches an imported writer through a local relay fails with the fixed text" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function inner(): number {
        \\  return 1;
        \\}
        \\
        \\function outer(): number {
        \\  return inner() + bump();
        \\}
        \\
        \\function tally(): Proof<number, "read_only"> {
        \\  return outer();
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("tally", rows[0].function);
    try testing.expectEqualStrings(
        "`tally` reaches a function in another file that writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching the writer.",
        rows[0].suggestion,
    );
}

test "a read_only helper over a clean export of a module that holds a writer passes" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function tally(): Proof<number, "read_only"> {
        \\  return peek();
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 0), rows.len);
}

test "a read_only helper that holds an imported module writer as a value fails" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function mapped(): Proof<number, "read_only"> {
        \\  return [1].map(bump)[0];
        \\}
        \\
        \\function held(): Proof<number, "read_only"> {
        \\  const f = bump;
        \\  return 1;
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("mapped", rows[0].function);
    try testing.expectEqualStrings("read_only", rows[0].spec);
    try testing.expectEqualStrings(
        "`mapped` reaches `bump` from `./b.ts`, which writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching `bump`.",
        rows[0].suggestion,
    );
    try testing.expectEqualStrings("held", rows[1].function);
    try testing.expectEqualStrings("read_only", rows[1].spec);
    try testing.expectEqualStrings(
        "`held` reaches `bump` from `./b.ts`, which writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching `bump`.",
        rows[1].suggestion,
    );
}

test "a read_only helper over a blocked import keeps the lower-bound text" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function tally(): Proof<number, "read_only"> {
        \\  return bump();
        \\}
    , .blocked);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("read_only", rows[0].spec);
    try testing.expectEqualStrings(
        "this function calls through a value whose body the compiler cannot see, so no property can be proved about it; call the helper by name instead.",
        rows[0].suggestion,
    );
}

test "pure and deterministic rows over an imported writer keep their generic text" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function tally(): Proof<number, "pure" | "deterministic"> {
        \\  return bump();
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("pure", rows[0].spec);
    try testing.expectEqualStrings(
        "remove module calls and clock or RNG reads so the helper stays pure.",
        rows[0].suggestion,
    );
    try testing.expectEqualStrings("deterministic", rows[1].spec);
    try testing.expectEqualStrings(
        "remove the clock or RNG read (Date.now, Math.random, performance.now) from the helper.",
        rows[1].suggestion,
    );
}

test "a chain of ten local functions to an imported writer fails read_only and is no lower bound" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function f0(): number { return bump(); }
        \\function f1(): number { return f0(); }
        \\function f2(): number { return f1(); }
        \\function f3(): number { return f2(); }
        \\function f4(): number { return f3(); }
        \\function f5(): number { return f4(); }
        \\function f6(): number { return f5(); }
        \\function f7(): number { return f6(); }
        \\function f8(): number { return f7(); }
        \\function f9(): number { return f8(); }
        \\function tally(): Proof<number, "read_only"> {
        \\  return f9();
        \\}
    , .with_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("tally", rows[0].function);
    try testing.expectEqualStrings(
        "`tally` reaches a function in another file that writes module state, so it cannot prove `read_only`: remove `read_only` from the capsule, or stop reaching the writer.",
        rows[0].suggestion,
    );
}

test "a read_only helper passes when the dependency export rows were built with no verifier write" {
    const allocator = testing.allocator;
    const rows = try analyzeAcrossFile(allocator, counter_dependency, read_only_tally_prefix ++
        \\function tally(): Proof<number, "read_only"> {
        \\  return bump();
        \\}
    , .without_writes);
    defer freeHelperRows(allocator, rows);
    try testing.expectEqual(@as(usize, 0), rows.len);
}

test "ModuleAnalysisSession freezes writes_module_state in imported effects" {
    const allocator = testing.allocator;
    var parsed_state = try parseSourceForTest(allocator, "function handler(req) { return Response.text('ok'); }");
    defer parsed_state.js_parser.deinit();
    const view = IrView.fromIRStore(&parsed_state.js_parser.nodes, &parsed_state.js_parser.constants);
    const parsed = ParsedModule.fromExisting(view, parsed_state.root, null);
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(allocator, parsed, .{});
    defer analysis.deinit();
    try analysis.complete();
    const selected = [_]ImportedEffect{.{ .slot = 0, .effect = .{ .callable = .{ .writes_module_state = true } } }};
    const changed = [_]ImportedEffect{.{ .slot = 0, .effect = .{ .callable = .{} } }};
    try analysis.setImportedEffects(&selected);
    _ = try analysis.pathEffectFacts();
    const equivalent = selected;
    try analysis.setImportedEffects(&equivalent);
    try testing.expectError(error.ImportedEffectsFrozen, analysis.setImportedEffects(&changed));
}

test "array suffix after a generic application is an array of the application" {
    try expectNoTypeDiagnostic("function f(x: Dict<string, number>[]): number { return x.length; }");
    try expectNoTypeDiagnostic("type Result<T, E> = { ok: T; error: E };\nfunction f(x: Result<number, string>[]): number { return x.length; }");
    try expectNoTypeDiagnostic("function f(x: Dict<string, number>[][]): number { return x[0].length; }");
}

// Rule: docs/typescript.md, optional record fields stay optional after lowering.
test "an omitted optional record field remains optional after lowering" {
    try expectNoTypeDiagnostic(
        \\type Item = { readonly id?: number; tags: string[][] };
        \\const value: Item = { tags: [["x"]] };
    );
}

// Rule: the admitted function-type boundary is fifteen parameters.
test "a fifteen-parameter function type accepts fifteen arguments" {
    try expectNoTypeDiagnostic(
        \\function invoke(f: (p0: number, p1: number, p2: number, p3: number, p4: number, p5: number, p6: number, p7: number, p8: number, p9: number, p10: number, p11: number, p12: number, p13: number, p14: number) => string): string {
        \\  return f(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14);
        \\}
    );
}

// Rule: comments in an arrow parameter list do not change the runtime arrow header.
test "an arrow parameter comment can contain an unmatched opening parenthesis" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const result = [1].map((value /* ( */) => value);
        \\  return Response.text(String(result[0]));
        \\}
    );
}

test "an imported Result accepts ok and err and a returned Result of its own type" {
    try expectNoTypeDiagnostic(
        \\import { err, ok } from "zttp:result";
        \\import type { Result } from "zttp:result";
        \\type DivideError = { kind: "division-by-zero" };
        \\function divide(n: number, d: number): Result<number, DivideError> {
        \\  if (d === 0) {
        \\    return err({ kind: "division-by-zero" });
        \\  }
        \\  return ok(n / d);
        \\}
    );
    try expectNoTypeDiagnostic(
        \\import type { Result } from "zttp:result";
        \\function pass(r: Result<number, string>): Result<number, string> {
        \\  return r;
        \\}
    );
}

test "an imported Result refuses a value of the wrong value type" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.return_type_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings("return type does not match declared return type", diagnostics[0].message);
        }
    };
    try withSession(testing.allocator,
        \\import { ok } from "zttp:result";
        \\import type { Result } from "zttp:result";
        \\function f(): Result<number, string> {
        \\  return ok("text");
        \\}
    , Probe.run);
}

test "an imported FetchError is the error and details of a failed fetch" {
    try expectNoTypeDiagnostic(
        \\import type { FetchError } from "zttp:fetch";
        \\function code(e: FetchError): string {
        \\  return e.error;
        \\}
    );
}

test "array brackets with trivia between them are an array" {
    try expectNoTypeDiagnostic("function f(x: number[ ]): number { return x.length; }");
    try expectNoTypeDiagnostic("function f(x: number[/* c */]): number { return x.length; }");
}

test "a top-level initializer with a builtin call that takes a non-function argument is admitted" {
    // The ZTS630 walk read every call argument as a function body, so a
    // string or number argument decoded unrelated data, recursed without end,
    // and crashed the check, or reported a false ZTS630.
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator,
        \\const a: string = "a,b".split(",").join("-");
        \\const n: number = Math.floor(1.5);
        \\function handler(req: Request): Response {
        \\  return Response.text([a, String(n)].join(""));
        \\}
    , Probe.run);
}

fn expectOneCountMismatch(source: []const u8, comptime message: []const u8) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(type_checker_mod.DiagnosticKind.arg_count_mismatch, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

test "builtin row call: Math.floor with no argument is ZTS202" {
    try expectOneCountMismatch(
        \\function f(): number { const r: number = Math.floor(); return r; }
    , "Math.floor takes 1 argument(s), got 0");
}

test "builtin row call: Math.pow with one argument is ZTS202" {
    try expectOneCountMismatch(
        \\function f(): number { const r: number = Math.pow(2); return r; }
    , "Math.pow takes 2 argument(s), got 1");
}

test "builtin row call: Object.keys with no argument is ZTS202" {
    try expectOneCountMismatch(
        \\function f(): string[] { const k: string[] = Object.keys(); return k; }
    , "Object.keys takes 1 argument(s), got 0");
}

test "builtin row call: Math.floor with two arguments is ZTS202" {
    try expectOneCountMismatch(
        \\function f(): number { const r: number = Math.floor(1.5, 2); return r; }
    , "Math.floor takes 1 argument(s), got 2");
}

test "builtin row call: String.prototype.split with three arguments is ZTS202" {
    try expectOneCountMismatch(
        \\function f(s: string): string[] { const p: string[] = s.split(",", 2, 3); return p; }
    , "String.prototype.split takes 0 to 2 argument(s), got 3");
}

test "builtin row call: an argument count in range is admitted" {
    try expectNoTypeDiagnostic(
        \\function f(s: string): number { const a: number = Math.floor(1.5); const b: number = Math.pow(2, 3); const c: string[] = s.split(","); const d: number = Math.max(); const e: string[] = Object.keys({ a: 1 }); return a + b + c.length + d + e.length; }
    );
}

test "Response.text with a number body is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): Response { return Response.text(1); }
    , "Response.text body must be a string, got 'number'");
}

test "Response.text with a body that may be undefined is ZTS203" {
    try expectOneArgMismatch(
        \\function f(u: string | undefined): Response { return Response.text(u); }
    , "Response.text body must be a string, got 'string | undefined'");
}

test "Response.html with an array body is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): Response { return Response.html([1, 2]); }
    , "Response.html body must be a string, got '[1, 2]'");
}

test "Response.redirect with a number url is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): Response { return Response.redirect(1, 301); }
    , "Response.redirect url must be a string, got 'number'");
}

test "Response helpers with a string first argument are admitted" {
    try expectNoTypeDiagnostic(
        \\function f(n: number): Response { const a = Response.text("x"); const b = Response.text(String(n)); const c = Response.html("<p>x</p>"); const d = Response.redirect("/a", 301); return d; }
    );
}

test "Response.rawJson with a number body is ZTS203" {
    try expectOneArgMismatch(
        \\function f(): Response { return Response.rawJson(1); }
    , "Response.rawJson body must be a string, got 'number'");
}

test "Response.text with no body is ZTS202" {
    try expectOneCountMismatch(
        \\function f(): Response { return Response.text(); }
    , "Response.text takes a body argument");
}

test "module initializer callback: an imported function passed to map is refused with ZTS630" {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            try expectOneInitializerEffect(session, 2, 21, callback_refusal);
        }
    };
    try withSession(testing.allocator,
        \\import { parseJson } from "zttp:json";
        \\const r = ["{}"].map(parseJson);
    , Probe.run);
}

/// The one type diagnostic that `source` must report, of `kind`, with its exact
/// message, at `line:column`. The strict checker must report none.
fn expectOneTypeDiagnosticAt(
    source: []const u8,
    comptime kind: type_checker_mod.DiagnosticKind,
    comptime message: []const u8,
    comptime line: u32,
    comptime column: u32,
) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.typeDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(kind, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
            const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(line, location.line);
            try testing.expectEqual(column, location.column);
            try testing.expectEqual(@as(usize, 0), session.resolved.strictDiagnostics().len);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

// Rule: tests/corpus/check/bad/call_with_wrong_argument_type (ZTS203, an argument that does not match the parameter type).
test "signature owner: a number argument for a string parameter is ZTS203 at the argument" {
    try expectOneTypeDiagnosticAt(
        \\const seed: number = 1;
        \\function identity(value: string): string { return value; }
        \\const r: string = identity(1);
    , .arg_type_mismatch, "argument type does not match parameter type: expected string, got 1", 3, 28);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200); a structural alias keeps its declared scalar type.
test "declaration body: a structural alias rejects the wrong scalar" {
    try expectOneTypeDiagnosticAt(
        \\type Label = string;
        \\const value: Label = 1;
    , .type_mismatch, "type '1' is not assignable to type 'string'", 2, 1);
}

// Rule: docs/typescript.md and ZTS200; each admitted declaration continuation keeps its complete body type.
test "declaration body: numeric and continuation forms reject wrong values" {
    try expectOneMismatch(
        \\type Numeric = 1;
        \\const value: Numeric = 2;
    , "type '2' is not assignable to type '1'");
    try expectOneMismatch(
        \\type LeadingUnion = | number;
        \\const value: LeadingUnion = "x";
    , "type '\"x\"' is not assignable to type 'number'");
    try expectOneMismatch(
        \\type LeadingIntersection = & number;
        \\const value: LeadingIntersection = "x";
    , "type '\"x\"' is not assignable to type 'number'");
    try expectOneMismatch(
        \\type Union = number |
        \\
        \\ string;
        \\const value: Union = true;
    , "type 'true' is not assignable to type 'number | string'");
    try expectOneMismatch(
        \\type Intersection = number &
        \\
        \\ { value: string };
        \\const value: Intersection = 1;
    , "type '1' is not assignable to type 'number & { value: string }'");
}

// Rule: docs/ts-restrictions.md, a raw initializer assigned to a nominal type reports ZTS200.
test "nominal brand: a raw string cannot initialize the branded alias" {
    try expectOneTypeDiagnosticAt(
        \\import type { Nominal } from "zttp:core";
        \\declare const userIdBrand: unique symbol;
        \\type UserId = Nominal<string, typeof userIdBrand>;
        \\const value: UserId = "x";
    , .type_mismatch, "type '\"x\"' is not assignable to type 'UserId'", 4, 1);
}

// Rule: docs/ts-restrictions.md, a direct arrow callback is checked against its typed callback position (ZTS203).
test "arrow owner: an annotated callback parameter that refuses the element is ZTS203 at the arrow" {
    try expectOneTypeDiagnosticAt(
        \\function f(): number { [1].map((value: string): string => value); return 0; }
    , .arg_type_mismatch, "callback parameter 'value' is 'string', but map passes '1'", 1, 32);
}

// Rule: tests/corpus/check/bad/wrong_return_type and docs/ts-restrictions.md (ZTS204, a returned value the declared return type does not admit).
test "nested return function type: the outer arrow owns the function return type" {
    try expectOneTypeDiagnosticAt(
        \\function f(): number { [0].map((): (value: string) => string => [""].map((value: string): string => value)); return 0; }
    , .return_type_mismatch, "return type does not match declared return type", 1, 32);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200) and docs/typescript.md, a const keeps its literal type under a base annotation.
test "grouped annotation: a grouped string annotation binds to its declaration" {
    try expectOneTypeDiagnosticAt(
        \\const input: number = 1; const text: (((string))) = input;
    , .type_mismatch, "type '1' is not assignable to type 'string'", 1, 26);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200, reported at the declaration).
test "nested typed initializer: the inner annotation reports at the inner declaration" {
    try expectOneTypeDiagnosticAt(
        \\function f(): number { const outer: number[] = [0].map(() => { const inner: string = 1; return 1; }); return 0; }
    , .type_mismatch, "type '1' is not assignable to type 'string'", 1, 64);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200) and call_with_wrong_argument_type (ZTS203), one case per annotation owner kind.
test "annotation owners: each syntax kind reports its own mismatch" {
    try expectOneTypeDiagnosticAt(
        \\type Id = string;
        \\const bad: Id = 1;
    , .type_mismatch, "type '1' is not assignable to type 'string'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\type Box<T> = { value: T };
        \\const bad: Box<string> = { value: 1 };
    , .type_mismatch, "type '{ value: 1 }' is not assignable to type '{ value: string }'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\function g(): number { let label: string = 1; label = "y"; return 0; }
    , .type_mismatch, "type '1' is not assignable to type 'string'", 1, 24);
    try expectOneTypeDiagnosticAt(
        \\function id<U>(value: U): U { return value; }
        \\const r: string = id<number>(1);
    , .type_mismatch, "type 'number' is not assignable to type 'string'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\function isString(candidate: unknown): candidate is string { return typeof candidate === "string"; }
        \\const b: string = isString(1);
    , .type_mismatch, "type 'boolean' is not assignable to type 'string'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\function id<U>(value: U): U { return value; }
        \\function g(seed: number): number { const r = id<string>(seed); return 0; }
    , .arg_type_mismatch, "argument type does not match parameter type: expected string, got number", 2, 57);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200); a sibling block binding of the same name is its own declaration.
test "sibling bindings: a mismatch in one sibling does not reach the other or the closure" {
    try expectOneTypeDiagnosticAt(
        \\function outer(value: string): string {
        \\  if (value === "") { const shared: number = "x"; }
        \\  if (value !== "") {
        \\    const shared: string = value;
        \\    return [1].map((item: number): string => { return shared; })[0] ?? shared;
        \\  }
        \\  return value;
        \\}
    , .type_mismatch, "type '\"x\"' is not assignable to type 'number'", 2, 23);
}

// Rule: tests/corpus/check/bad/call_with_wrong_argument_type (ZTS203); the second parameter owns its own annotation.
test "parameter owners: the second parameter keeps its own annotation" {
    try expectOneTypeDiagnosticAt(
        \\function helper(skip: number, value: string): number { return 1; }
        \\const r: number = helper(1, 2);
    , .arg_type_mismatch, "argument type does not match parameter type: expected string, got 2", 2, 29);
}

// Rule: docs/typescript.md narrowing and tests/corpus/check/bad/number_assigned_to_string (ZTS200); a predicate whose words are tab-separated still narrows.
test "predicate with tab separators narrows the guarded value" {
    try expectOneTypeDiagnosticAt(
        "function isStr(value: unknown): value\tis\tstring { return typeof value === \"string\"; }\n" ++
            "function f(v: unknown): number { if (isStr(v)) { const n: number = v; return n; } return 0; }",
        .type_mismatch,
        "type 'string' is not assignable to type 'number'",
        2,
        50,
    );
}

// Rule: docs/typescript.md narrowing and tests/corpus/check/bad/number_assigned_to_string (ZTS200); a keyword-spelled target parses only the narrowing.
test "predicate with a keyword-spelled target narrows to the named type" {
    try expectOneTypeDiagnosticAt(
        "function byReadonly(readonly: unknown): readonly is string { return typeof readonly === \"string\"; }\n" ++
            "function f(v: unknown): number { if (byReadonly(v)) { const n: number = v; return n; } return 0; }",
        .type_mismatch,
        "type 'string' is not assignable to type 'number'",
        2,
        55,
    );
}

// Rule: docs/typescript.md narrowing and tests/corpus/check/bad/number_assigned_to_string (ZTS200); a target named like a primitive is a name, not the type.
test "predicate with a primitive-named target narrows to the named type" {
    try expectOneTypeDiagnosticAt(
        "function byPrimitive(string: unknown): string is number { return typeof string === \"number\"; }\n" ++
            "function f(v: unknown): number { if (byPrimitive(v)) { const s: string = v; return 0; } return 0; }",
        .type_mismatch,
        "type 'number' is not assignable to type 'string'",
        2,
        56,
    );
}

// Rule: docs/typescript.md narrowing and tests/corpus/check/bad/number_assigned_to_string (ZTS200); whitespace before the body does not change the narrowed type.
test "predicate with trailing spaces before the body narrows to the named type" {
    try expectOneTypeDiagnosticAt(
        "function isStr(value: unknown): value is string   { return typeof value === \"string\"; }\n" ++
            "function f(v: unknown): number { if (isStr(v)) { const n: number = v; return n; } return 0; }",
        .type_mismatch,
        "type 'string' is not assignable to type 'number'",
        2,
        50,
    );
}

// Rule: docs/ts-restrictions.md ZTS211 rows; a predicate target that names no annotated parameter is refused.
test "predicate target that names no parameter is ZTS211 at the function" {
    try expectOneTypeDiagnosticAt(
        "function guard(value: unknown): missing is string { return true; }",
        .invalid_type_predicate,
        "type predicate on 'guard' does not name an annotated parameter of 'guard'",
        1,
        1,
    );
}

// Rule: docs/ts-restrictions.md ZTS211 rows; a type predicate on an arrow function is refused.
test "arrow predicate is ZTS211 at the arrow" {
    try expectOneTypeDiagnosticAt(
        "function f(xs: unknown[]): string { const r = xs.map((value: unknown): value is string => typeof value === \"string\"); return \"\"; }",
        .invalid_type_predicate,
        "type predicate '<anonymous>' must be a named module-level function declaration",
        1,
        54,
    );
}

// Rule: docs/typescript.md narrowing; a quoted return text is a string literal type, not a predicate.
test "quoted predicate text is a string literal return type" {
    try expectOneTypeDiagnosticAt(
        "function guard(value: unknown): \"x is y\" { return \"x is y\"; }\n" ++
            "const n: number = guard(1);",
        .type_mismatch,
        "type '\"x is y\"' is not assignable to type 'number'",
        2,
        1,
    );
}

// Rule: tests/corpus/check/bad/call_with_wrong_argument_type (ZTS203); an explicit type argument fixes the parameter type.
test "explicit call: a number argument for an explicit string type argument is ZTS203 at the argument" {
    try expectOneTypeDiagnosticAt(
        \\function identity<T>(value: T): T { return value; }
        \\const result: string = identity<string>(1);
    , .arg_type_mismatch, "argument type does not match parameter type: expected string, got 1", 2, 41);
}

// Rule: docs/ts-restrictions.md, a generic declaration with eight type parameters passes `zts check`; eight explicit type arguments are accepted.
test "explicit call: eight type arguments are accepted" {
    try expectNoTypeDiagnostic(
        \\function id<A, B, C, D, E, F, G, H>(value: A): A { return value; }
        \\const result: number = id<number,string,boolean,null,undefined,unknown,number,string>(1);
    );
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200); the explicit type argument `Box<number>` instantiates the alias.
test "explicit call: an applied generic alias argument instantiates the alias" {
    try expectOneTypeDiagnosticAt(
        \\type Box<T> = { value: T };
        \\function id<U>(value: U): U { return value; }
        \\const r: Box<string> = id<Box<number>>({ value: 1 });
    , .type_mismatch, "type '{ value: number }' is not assignable to type '{ value: string }'", 3, 1);
    try expectOneTypeDiagnosticAt(
        \\type Outer<T> = { v: T };
        \\type Inner<T> = { w: T };
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id<Outer<Inner<string>>>({ v: { w: "x" } });
    , .type_mismatch, "type '{ v: { w: string } }' is not assignable to type 'string'", 4, 1);
}

// The generic alias rules in docs/typescript.md determine each expected type.
test "generic alias annotations retain type arguments through nested and adjacent syntax" {
    try expectOneTypeDiagnosticAt(
        \\type Wide<A,B,C,D,E,F,G,H> = H;
        \\const value: Wide<string,string,string,string,string,string,string,number> = "x";
    , .type_mismatch, "type '\"x\"' is not assignable to type 'number'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\type Box<T> = { values: T[] };
        \\const value: Box<number> = { values: ["x"] };
    , .type_mismatch, "type '{ values: \"x\"[] }' is not assignable to type '{ values: number[] }'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\type Box<T extends Dict<string, number>> = number;
        \\const value: Box<Dict<string, number>> = "x";
    , .type_mismatch, "type '\"x\"' is not assignable to type 'number'", 2, 1);
    try expectOneTypeDiagnosticAt(
        \\type Box<T>=T;
        \\const value:Box<number>="x";
    , .type_mismatch, "type '\"x\"' is not assignable to type 'number'", 2, 1);
}

// The alias_before_parameter case in precompile_check_tests.zig checks this name rule for a function.
test "a generic alias body resolves an earlier type alias with the parameter name" {
    try expectOneTypeDiagnosticAt(
        \\type T = number;
        \\type Box<T> = T;
        \\const value: Box<string> = "x";
    , .type_mismatch, "type '\"x\"' is not assignable to type 'number'", 3, 1);
}

// Rule: tests/corpus/check/bad/number_assigned_to_string (ZTS200); a `<` that does not open an adjacent type argument list is a comparison of type boolean.
test "comparison: a less-than that is not an explicit call is a boolean comparison" {
    try expectOneTypeDiagnosticAt(
        \\const id: number = 1;
        \\const x: number = 2;
        \\const r: string = id<x> (id);
    , .type_mismatch, "type 'boolean' is not assignable to type 'string'", 3, 1);
    try expectOneTypeDiagnosticAt(
        \\const seed: number = 1;
        \\const value: number = 2;
        \\const other: number = 3;
        \\const r: string = seed < value && other > (seed);
    , .type_mismatch, "type 'boolean' is not assignable to type 'string'", 4, 1);
    try expectOneTypeDiagnosticAt(
        \\const id: number = 1;
        \\function x(value: number): number { return value; }
        \\const r: string = id<x(id);
    , .type_mismatch, "type 'boolean' is not assignable to type 'string'", 3, 1);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "explicit call: nine type arguments for one type parameter report the written count" {
    try expectOneTypeDiagnosticAt(
        \\function id<T>(value: T): T { return value; }
        \\const r = id<number,number,number,number,number,number,number,number,number>(1);
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 9", 2, 77);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "explicit call: nine type arguments for eight type parameters are refused" {
    try expectOneTypeDiagnosticAt(
        \\function id8<A, B, C, D, E, F, G, H>(value: A): A { return value; }
        \\const r = id8<number,string,boolean,null,undefined,unknown,number,string,number>(1);
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 8, got 9", 2, 81);
}

// Rule: tests/corpus/check/bad/call_with_too_many_arguments (ZTS202); a generic function with a typed parameter declares one value parameter.
test "explicit call: a typed generic function refuses a second value argument with ZTS202" {
    try expectOneTypeDiagnosticAt(
        \\function identity<T>(value: T): T { return value; }
        \\const a: number = identity(1);
        \\const b: number = identity(1, 2);
    , .arg_count_mismatch, "wrong number of arguments: expected 1, got 2", 3, 27);
}

/// The one strict diagnostic that `source` must report, of `kind`, with its exact
/// message, at `line:column`. The type checker must report none.
fn expectOneStrictDiagnosticAt(
    source: []const u8,
    comptime kind: strict_checker_mod.DiagnosticKind,
    comptime message: []const u8,
    comptime line: u32,
    comptime column: u32,
) !void {
    const Probe = struct {
        fn run(session: Session) anyerror!void {
            const diagnostics = session.resolved.strictDiagnostics();
            try testing.expectEqual(@as(usize, 1), diagnostics.len);
            try testing.expectEqual(kind, diagnostics[0].kind);
            try testing.expectEqualStrings(message, diagnostics[0].message);
            const location = session.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(line, location.line);
            try testing.expectEqual(column, location.column);
            try testing.expectEqual(@as(usize, 0), session.resolved.typeDiagnostics().len);
        }
    };
    try withSession(testing.allocator, source, Probe.run);
}

// Rule: docs/ts-restrictions.md, a named function without parameter or return annotations (ZTS601); a comment around the name or the type parameter list does not move the diagnostic off the parameter list.
test "generic function: a comment around the name or the type parameter list leaves one ZTS601 at the parameter list" {
    const message = "strict ZigTS requires explicit function parameter and return types";
    try expectOneStrictDiagnosticAt(
        "function /* arbitrary // <text> */ identity<T>(value) { return value; }",
        .missing_public_annotation,
        message,
        1,
        47,
    );
    try expectOneStrictDiagnosticAt(
        "function // arbitrary /* text */\nidentity<T>(value) { return value; }",
        .missing_public_annotation,
        message,
        2,
        12,
    );
    try expectOneStrictDiagnosticAt(
        "function identity<T>/* arbitrary // <text> */(value) { return value; }",
        .missing_public_annotation,
        message,
        1,
        46,
    );
    try expectOneStrictDiagnosticAt(
        "function identity<T>// arbitrary /* text */\n(value) { return value; }",
        .missing_public_annotation,
        message,
        2,
        1,
    );
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "explicit call: two type arguments for one type parameter are refused" {
    try expectOneTypeDiagnosticAt(
        \\function identity<T>(value: T): T { return value; }
        \\const r = identity<number, string>(1);
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 2", 2, 35);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210); two generic functions in one source each declare their own list.
test "explicit call: the first of two generic functions counts only its own type parameter" {
    try expectOneTypeDiagnosticAt(
        \\function outer<T>(value: T): T { return value; }
        \\function inner<U>(item: U): U { return item; }
        \\const r = outer<number, string>(1);
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 2", 3, 32);
    try expectNoTypeDiagnostic(
        \\function outer<T>(value: T): T { return value; }
        \\function inner<U>(item: U): U { return item; }
        \\const a: number = outer<number>(1);
        \\const b: string = inner<string>("x");
    );
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210); a comma inside a string literal constraint does not declare a parameter.
test "explicit call: a comma inside a string literal in a generic constraint does not declare a parameter" {
    try expectNoTypeDiagnostic(
        \\function f<T extends "a,b">(a: T): T { return a; }
        \\const r: "a,b" = f<"a,b">("a,b");
    );
    try expectOneTypeDiagnosticAt(
        \\function f<T extends "a,b">(a: T): T { return a; }
        \\const r = f<"a,b", string>("a,b");
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 2", 2, 27);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210); angle brackets inside a string literal constraint are not nesting.
test "explicit call: angle brackets inside a string literal constraint are not nesting" {
    try expectNoTypeDiagnostic(
        \\function f<T extends "<<<<<<<<<<<<<<<<">(a: T): T { return a; }
        \\const r: "<<<<<<<<<<<<<<<<" = f<"<<<<<<<<<<<<<<<<">("<<<<<<<<<<<<<<<<");
    );
    try expectOneTypeDiagnosticAt(
        \\function f<T extends "<<<<<<<<<<<<<<<<">(a: T): T { return a; }
        \\const r = f<"<<<<<<<<<<<<<<<<", string>("<<<<<<<<<<<<<<<<");
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 2", 2, 40);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210); a comma inside a comment does not declare a parameter.
test "explicit call: a comma inside a comment in a generic parameter list does not declare a parameter" {
    try expectNoTypeDiagnostic(
        \\function f<T /*,*/>(a: T): T { return a; }
        \\const r: number = f<number>(1);
    );
    try expectOneTypeDiagnosticAt(
        \\function f<T /*,*/>(a: T): T { return a; }
        \\const r = f<number, string>(1);
    , .type_argument_count_mismatch, "wrong number of type arguments: expected 1, got 2", 2, 28);
}

// Rule: docs/ts-restrictions.md, a violated constraint (ZTS209); an `=` inside a string literal constraint does not end the constraint.
test "generic alias: an equals sign inside a string literal constraint stays in the constraint" {
    try expectOneTypeDiagnosticAt(
        \\type Box<T extends "a=b"> = number;
        \\const value: Box<string> = undefined;
    , .type_constraint_violation, "type argument string for 'T' does not satisfy constraint \"a=b\"", 2, 1);
}

// Rule: docs/ts-restrictions.md, a violated constraint (ZTS209); the `=>` of an arrow constraint is not a default.
test "generic alias: an arrow type constraint stays whole" {
    try expectOneTypeDiagnosticAt(
        \\type Box<T extends (x:string)=>number> = number;
        \\const value: Box<string> = undefined;
    , .type_constraint_violation, "type argument string for 'T' does not satisfy constraint (x: string) => number", 2, 1);
}

// Rule: docs/ts-restrictions.md, a violated constraint (ZTS209); an `=` inside a comment in a constraint does not end the constraint.
test "generic alias: an equals sign inside a comment in a constraint stays in the constraint" {
    try expectOneTypeDiagnosticAt(
        \\type Wrap<A> = { v: A };
        \\type Box<T extends Wrap<string /* = */>> = number;
        \\const value: Box<string> = undefined;
    , .type_constraint_violation, "type argument string for 'T' does not satisfy constraint { v: string }", 3, 1);
}

// Rule: docs/ts-restrictions.md, a violated constraint (ZTS209); a comma inside a string literal or a comment does not declare a parameter, so one type argument is the right count.
test "generic alias: a comma inside a constraint string or a parameter comment does not declare a parameter" {
    try expectNoTypeDiagnostic(
        \\type Box<T extends "a,b"> = T;
        \\const v: Box<"a,b"> = "a,b";
    );
    try expectNoTypeDiagnostic(
        \\type Box<T /*,*/> = T;
        \\const v: Box<number> = 1;
    );
    try expectOneFrontendRefusalAt(
        \\type Box<T extends "a,b"> = T;
        \\const v: Box<"a,b", "a,b"> = "a,b";
    , .type_argument_count, "wrong number of type arguments: expected 1, got 2", 2, 10);
    try expectOneFrontendRefusalAt(
        \\type Box<T /*,*/> = T;
        \\const v: Box<number, number> = 1;
    , .type_argument_count, "wrong number of type arguments: expected 1, got 2", 2, 10);
}

fn expectOneFrontendRefusalAt(
    source: []const u8,
    kind: parser_mod.ErrorKind,
    message: []const u8,
    line: u32,
    column: u32,
) !void {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(testing.allocator, testing.allocator, source, "refusal.ts");
    defer frontend.deinit();
    const errors = frontend.parserErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqual(kind, errors[0].kind);
    try testing.expectEqualStrings(message, errors[0].message);
    try testing.expectEqual(line, errors[0].location.line);
    try testing.expectEqual(column, errors[0].location.column);
    try testing.expect(frontend.acceptedCapabilities() == null);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: two type arguments for one type parameter in a parameter annotation are refused at the alias name" {
    try expectOneFrontendRefusalAt(
        \\type Box<T> = { v: T };
        \\function f(b: Box<number, string>): number { return 1; }
    , .type_argument_count, "wrong number of type arguments: expected 1, got 2", 2, 15);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: two type arguments in an alias body are refused although the alias is unused" {
    try expectOneFrontendRefusalAt(
        \\type Box<T> = { v: T };
        \\type Two = Box<number, string>;
    , .type_argument_count, "wrong number of type arguments: expected 1, got 2", 2, 12);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: a bare reference to a one-parameter alias is refused at the alias name" {
    try expectOneFrontendRefusalAt(
        \\type Box<T> = { v: T };
        \\function f(b: Box): number { return 1; }
    , .type_argument_count, "wrong number of type arguments: expected 1, got 0", 2, 15);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: a bare reference in a type parameter constraint is refused" {
    try expectOneFrontendRefusalAt(
        \\type Box<T> = { v: T };
        \\function f<U extends Box>(u: U): number { return 1; }
    , .type_argument_count, "wrong number of type arguments: expected 1, got 0", 2, 22);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: two type arguments inside an explicit call type argument are refused" {
    try expectOneFrontendRefusalAt(
        \\type Box<T> = { v: T };
        \\function g<U>(u: U): U { return u; }
        \\const n = g<Box<number, string>>({ v: 1 });
    , .type_argument_count, "wrong number of type arguments: expected 1, got 2", 3, 13);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "generic alias: one type argument for two type parameters is refused" {
    try expectOneFrontendRefusalAt(
        \\type Pair<A, B> = { a: A; b: B };
        \\const p: Pair<number> = { a: 1, b: 2 };
    , .type_argument_count, "wrong number of type arguments: expected 2, got 1", 2, 10);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210).
test "type alias: a type argument for an alias without type parameters is refused" {
    try expectOneFrontendRefusalAt(
        \\type N = number;
        \\const v: N<string> = 1;
    , .type_argument_count, "wrong number of type arguments: expected 0, got 1", 2, 10);
}

// Rule: docs/ts-restrictions.md, a wrong number of explicit type arguments (ZTS210); a type parameter named like the alias is not a reference to the alias.
test "generic alias: a function type parameter named like the alias is not a reference to the alias" {
    try expectNoTypeDiagnostic(
        \\type Box<T> = { v: T };
        \\function f<Box>(x: Box): Box { return x; }
    );
}

// Rule: docs/ts-restrictions.md, bitwise operators (ZTS001).
test "explicit call: a combined << opener is the bitwise operator ZTS001" {
    var parser = try JsParser.initAdmission(
        testing.allocator,
        testing.allocator,
        \\function id<T>(value: T): T { return value; }
        \\const r = id<<string>>("a");
    ,
        .compile,
    );
    defer parser.deinit();
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings(
        "bitwise operators are not supported; use arithmetic or a comparison",
        errors[0].message,
    );
    try testing.expectEqual(@as(u32, 2), errors[0].location.line);
    try testing.expectEqual(@as(u32, 13), errors[0].location.column);
}

fn expectOneUnsupportedAt(source: []const u8, message: []const u8, line: u32, column: u32) !void {
    var parser = try JsParser.initAdmission(testing.allocator, testing.allocator, source, .compile);
    defer parser.deinit();
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("unsupported_feature", @tagName(errors[0].kind));
    try testing.expectEqualStrings(message, errors[0].message);
    try testing.expectEqual(line, errors[0].location.line);
    try testing.expectEqual(column, errors[0].location.column);
}

const type_parameter_not_a_name_message =
    "a type parameter is a name with an optional `extends` constraint; write a name such as `T`";

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a number is not a name" {
    try expectOneUnsupportedAt(
        "function g<1>(value: number): number { return value; }",
        type_parameter_not_a_name_message,
        1,
        12,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a second word after the name is refused" {
    try expectOneUnsupportedAt(
        "function g<T U>(value: T): T { return value; }",
        type_parameter_not_a_name_message,
        1,
        14,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: extends with no constraint is refused" {
    try expectOneUnsupportedAt(
        "function g<T extends>(value: T): T { return value; }",
        type_parameter_not_a_name_message,
        1,
        21,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a combined << opener is refused" {
    try expectOneUnsupportedAt(
        "function g<<T>>(value: T): T { return value; }",
        type_parameter_not_a_name_message,
        1,
        11,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a type declaration is checked" {
    try expectOneUnsupportedAt(
        "type Box<1> = { v: number };",
        type_parameter_not_a_name_message,
        1,
        10,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a combined << opener on a type declaration is refused" {
    try expectOneUnsupportedAt(
        "type Box<<T>> = { v: T };",
        type_parameter_not_a_name_message,
        1,
        9,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "explicit call: a type argument that opens with < is refused" {
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r = id< <string>>("a");
    ,
        "this type syntax is not supported; write an admitted type from section 5.7 of the specification",
        2,
        15,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: comments and constraints stay admitted" {
    var parser = try JsParser.initAdmission(
        testing.allocator,
        testing.allocator,
        \\function fa</* c */ T>(value: T): T { return value; }
        \\function fb<T /* c */ extends string>(value: T): T { return value; }
        \\function fc<A, B extends { a: number; b: string }>(a: A, b: B): A { return a; }
        \\function fd<
        \\  A,
        \\  B extends string
        \\>(a: A, b: B): A { return a; }
    ,
        .compile,
    );
    defer parser.deinit();
    _ = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.getErrors().len);
}

// Rule: docs/ts-restrictions.md, a duplicate type parameter (ZTS018).
test "type parameter: a repeated name after a comment is a duplicate" {
    var parser = try JsParser.initAdmission(
        testing.allocator,
        testing.allocator,
        "function f<T, /* c */ T>(value: T): T { return value; }",
        .compile,
    );
    defer parser.deinit();
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("duplicate_parameter", @tagName(errors[0].kind));
    try testing.expectEqualStrings("this type parameter name is already declared", errors[0].message);
    try testing.expectEqual(@as(u32, 1), errors[0].location.line);
    try testing.expectEqual(@as(u32, 23), errors[0].location.column);
}

const type_syntax_not_supported_message =
    "this type syntax is not supported; write an admitted type from section 5.7 of the specification";

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: an empty list is refused" {
    try expectOneUnsupportedAt(
        "function g<>(value: number): number { return value; }",
        type_parameter_not_a_name_message,
        1,
        12,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: an empty type declaration list is refused" {
    try expectOneUnsupportedAt(
        "type B<> = number;",
        type_parameter_not_a_name_message,
        1,
        8,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type parameter: a list with only a comment is empty" {
    try expectOneUnsupportedAt(
        "function g</* c */>(value: number): number { return value; }",
        type_parameter_not_a_name_message,
        1,
        19,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "type reference: an empty type argument list is refused" {
    try expectOneUnsupportedAt(
        \\type Box<T> = { v: T };
        \\const value: Box<> = { v: 1 };
    ,
        type_syntax_not_supported_message,
        2,
        18,
    );
}

// Rule: docs/ts-restrictions.md, type parameters on an arrow (ZTS001).
test "type parameter: an empty arrow list reports the arrow once" {
    try expectOneUnsupportedAt(
        "const f = <>(x: number): number => x;",
        "type parameters on an arrow are not supported; write the arrow without them, or a module-level generic function",
        1,
        11,
    );
}

// Rule: docs/ts-restrictions.md, an unrecognized type (ZTS001).
test "explicit call: an empty type argument list is refused" {
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id<>(1);
    ,
        type_syntax_not_supported_message,
        2,
        22,
    );
}

// Rule: docs/ts-restrictions.md, an empty type parameter or type argument (ZTS001).
test "type parameter: a piece with only a comment is empty" {
    try expectOneUnsupportedAt(
        "function g<T, /* c */>(value: T): T { return value; }",
        "an empty type parameter is not supported; remove the extra comma",
        1,
        13,
    );
    try expectOneUnsupportedAt(
        "function g</* a */, T>(value: T): T { return value; }",
        "an empty type parameter is not supported; remove the extra comma",
        1,
        11,
    );
}

// Rule: docs/ts-restrictions.md, an empty type parameter or type argument (ZTS001).
test "explicit call: a type argument with only a comma or a comment is refused" {
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id</* c */>(1);
    ,
        type_syntax_not_supported_message,
        2,
        29,
    );
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id<,number>(1);
    ,
        type_syntax_not_supported_message,
        2,
        22,
    );
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id<number,>(1);
    ,
        type_syntax_not_supported_message,
        2,
        29,
    );
    try expectOneUnsupportedAt(
        \\function id<T>(value: T): T { return value; }
        \\const r: string = id<,>(1);
    ,
        type_syntax_not_supported_message,
        2,
        22,
    );
}

// Rule: docs/ts-restrictions.md, an empty type parameter or type argument (ZTS001).
test "type reference: a trailing comma before the closing angle is refused" {
    try expectOneUnsupportedAt(
        \\type B<T> = { v: T };
        \\const x: B<number,> = { v: 1 };
    ,
        type_syntax_not_supported_message,
        2,
        19,
    );
    try expectOneUnsupportedAt(
        \\type B<T> = { v: T };
        \\const x: B<number, /* c */> = { v: 1 };
    ,
        type_syntax_not_supported_message,
        2,
        27,
    );
}

// Rule: docs/ts-restrictions.md, `any` in any position (ZTS041).
test "explicit call: any as a type argument is ZTS041 at the any" {
    const source =
        \\function id<T>(value: T): T { return value; }
        \\const seed: number = 1;
        \\const r: number = id<any>(seed);
    ;
    const failure = (try source_frontend_mod.checkSourceAdmission(std.testing.allocator, source)) orelse
        return error.TestUnexpectedResult;
    const diagnostic = switch (failure) {
        .diagnostic => |value| value,
        .unterminated_comment => return error.TestUnexpectedResult,
    };
    const mapped = source_frontend_mod.sourceDiagnosticFromAdmission(source, diagnostic);
    try std.testing.expectEqual(@as(@TypeOf(mapped.kind), .any_type), mapped.kind);
    try std.testing.expectEqual(@as(u32, 3), mapped.line);
    try std.testing.expectEqual(@as(u32, 22), mapped.column);
}

// Rule: docs/ts-restrictions.md, `any` in any position (ZTS041).
test "generic constraint: any as a constraint is ZTS041 at the any" {
    const source = "function f<T extends any>(x: T): T { return x; }";
    const failure = (try source_frontend_mod.checkSourceAdmission(std.testing.allocator, source)) orelse
        return error.TestUnexpectedResult;
    const diagnostic = switch (failure) {
        .diagnostic => |value| value,
        .unterminated_comment => return error.TestUnexpectedResult,
    };
    const mapped = source_frontend_mod.sourceDiagnosticFromAdmission(source, diagnostic);
    try std.testing.expectEqual(@as(@TypeOf(mapped.kind), .any_type), mapped.kind);
    try std.testing.expectEqual(@as(u32, 1), mapped.line);
    try std.testing.expectEqual(@as(u32, 22), mapped.column);
}

fn prepareStrictSourceSession(
    source: []const u8,
    path: []const u8,
    frontend: *source_frontend_mod.DirectCheckSource,
    session: *ModuleAnalysisSession,
) !void {
    const allocator = testing.allocator;
    try frontend.initCompileInPlace(allocator, allocator, source, path);
    errdefer frontend.deinit();
    const accepted = frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
    var parsed = ParsedModule.fromAdmittedParser(
        &frontend.parser,
        accepted.root,
        accepted.atoms,
        path,
    );
    parsed.scopes = &frontend.parser.scopes;
    try session.initFull(allocator, parsed, .{
        .source_types = .{ .direct = path },
        .strict = true,
    });
    errdefer session.deinit();
    try session.complete();
}

fn expectCleanHelperResolution(session: *ModuleAnalysisSession) !void {
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);
}

fn strictHelperCapsules(source: []const u8) !function_specs_mod.CapsuleTable {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    var session: ModuleAnalysisSession = .{};
    try prepareStrictSourceSession(source, "helper-capsule.ts", &frontend, &session);
    defer frontend.deinit();
    defer session.deinit();
    try expectCleanHelperResolution(&session);
    return session.dischargeHelperCapsules(.{});
}

fn expectFunctionValueRefusal(source: []const u8) !void {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    var session: ModuleAnalysisSession = .{};
    try prepareStrictSourceSession(source, "helper-capsule.ts", &frontend, &session);
    defer frontend.deinit();
    defer session.deinit();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);
    const diagnostics = resolved.typeDiagnostics();
    try testing.expectEqual(@as(usize, 1), diagnostics.len);
    try testing.expectEqualStrings("ZTS217", diagnostic_catalog_mod.typeCode(diagnostics[0].kind));
    try testing.expectEqual(type_checker_mod.DiagnosticKind.function_value_binding, diagnostics[0].kind);
    try testing.expectEqualStrings("a declaration cannot hold a function value", diagnostics[0].message);
    const location = resolved.parsed.ir_view.getLoc(diagnostics[0].node) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 2), location.line);
    try testing.expectEqual(@as(u32, 1), location.column);
}

test "typed helper discharge proves clean and clock properties" {
    const allocator = testing.allocator;
    var table = try strictHelperCapsules(
        \\function clean(value: string): string { return value; }
        \\function nowMs(): number { return Date.now(); }
        \\function handler(req: Request): Response { return Response.text(clean(req.method)); }
    );
    defer table.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), table.capsules.items.len);
    try testing.expectEqualStrings("clean", table.capsules.items[0].name);
    try testing.expectEqualStrings("nowMs", table.capsules.items[1].name);
    try testing.expect(table.byName("handler") == null);
    const clean = table.byName("clean") orelse return error.MissingCapsule;
    try testing.expect(clean.proven.pure);
    try testing.expect(clean.proven.total);
    try testing.expect(clean.proven.deterministic);
    try testing.expect(clean.proven.read_only);
    try testing.expectEqual(@as(usize, 0), clean.diagnostics.items.len);
    const clock = table.byName("nowMs") orelse return error.MissingCapsule;
    try testing.expect(!clock.proven.pure);
    try testing.expect(clock.proven.total);
    try testing.expect(!clock.proven.deterministic);
    try testing.expectEqual(@as(usize, 0), clock.diagnostics.items.len);
}

test "typed helper discharge denies total for a possible fallthrough" {
    const allocator = testing.allocator;
    var table = try strictHelperCapsules(
        "function maybe(flag: boolean): number { if (flag) { return 1; } }",
    );
    defer table.deinit(allocator);
    const maybe = table.byName("maybe") orelse return error.MissingCapsule;
    try testing.expect(!maybe.proven.total);
}

test "typed helper discharge denies total for admitted recursion and refuses function values" {
    const allocator = testing.allocator;
    const sources = [_][]const u8{
        "type Callback = (value: number) => number;\nfunction wrap(o: { a: Callback }): { a: Callback } { return o; }\nfunction down(n: number): number { const o = { a: down }; return wrap(o).a(n); }",
        "function down(n: number): number { return [down][0](n); }",
        "type Callback = (value: number) => number;\nfunction apply(f: Callback, n: number): number { return f(n); }\nfunction down(n: number): number { return apply(down, n); }",
        "function down(n: number): number { return [n].map(down)[0] ?? n; }",
        "type Callback = (value: number) => number;\nfunction down(n: number): number { return [n].reduce((acc: Callback, x: number): Callback => acc, down)(n); }",
        "function down(n: number): number { return down(n); }",
    };
    for (sources) |source| {
        var table = try strictHelperCapsules(source);
        defer table.deinit(allocator);
        const down = table.byName("down") orelse return error.MissingCapsule;
        try testing.expect(!down.proven.holds(.total));
    }
    try expectFunctionValueRefusal(
        \\function same(n: number): number { return n; }
        \\let slot = same;
        \\function down(items: number[], n: number): number { return items.map(slot)[0] ?? n; }
        \\function viaDown(x: number): number { return down([x], x); }
        \\function arm(n: number): number { slot = viaDown; return n; }
    );
    try expectFunctionValueRefusal(
        \\function same(n: number): number { return n; }
        \\let slot = same;
        \\function down(n: number): number { return slot(n); }
        \\function arm(n: number): number { slot = down; return n; }
    );
}

test "typed helper discharge proves total for closed helpers" {
    const allocator = testing.allocator;
    var table = try strictHelperCapsules(
        \\function fmt(x: number): string { return String(x); }
        \\function norm(s: string): string { return s.trim().toLowerCase(); }
        \\function all(items: number[]): string[] { return items.map(fmt); }
        \\function pick(items: number[]): number[] { return items.filter((x) => x > 1); }
    );
    defer table.deinit(allocator);
    try testing.expectEqual(@as(usize, 4), table.capsules.items.len);
    try testing.expect((table.byName("fmt") orelse return error.MissingCapsule).proven.holds(.total));
    try testing.expect((table.byName("norm") orelse return error.MissingCapsule).proven.holds(.total));
    try testing.expect((table.byName("all") orelse return error.MissingCapsule).proven.holds(.total));
    try testing.expect((table.byName("pick") orelse return error.MissingCapsule).proven.holds(.total));
}

test "typed imported helper capsules preserve declared proof names" {
    const allocator = testing.allocator;
    var table = try analyzeAcrossFileCapsules(allocator, counter_dependency,
        \\import { bump, peek } from "./b.ts";
        \\function tally(): Proof<number, "read_only"> { return bump(); }
        \\function quiet(): Proof<number, "read_only"> { return peek(); }
        \\function local(): Proof<number, "read_only"> { return 1; }
    , .with_writes, &.{ "bump", "peek" });
    defer table.deinit(allocator);
    try testing.expectEqual(@as(usize, 3), table.capsules.items.len);
    const cases = [_]struct { name: []const u8, read_only: bool }{
        .{ .name = "tally", .read_only = false },
        .{ .name = "quiet", .read_only = true },
        .{ .name = "local", .read_only = true },
    };
    for (table.capsules.items, cases) |capsule, case| {
        try testing.expectEqualStrings(case.name, capsule.name);
        try testing.expectEqual(@as(usize, 1), capsule.declared.items.len);
        try testing.expectEqualStrings("read_only", capsule.declared.items[0]);
        try testing.expectEqual(case.read_only, capsule.proven.read_only);
    }
    const tally = table.capsules.items[0];
    try testing.expectEqual(@as(usize, 1), tally.diagnostics.items.len);
    try testing.expectEqual(.not_discharged, tally.diagnostics.items[0].kind);
    try testing.expectEqualStrings("read_only", tally.diagnostics.items[0].spec_name);
    try testing.expectEqual(@as(usize, 0), table.capsules.items[1].diagnostics.items.len);
    try testing.expectEqual(@as(usize, 0), table.capsules.items[2].diagnostics.items.len);
}

const typed_effect_helpers_source =
    \\import { fetch } from "zttp:fetch";
    \\export function fetchData(): Effects<string, "network"> {
    \\  fetch("https://effects.example/");
    \\  return "queued";
    \\}
    \\export function clean(value: string): Proof<string, "read_only"> {
    \\  return value.trim();
    \\}
;

const typed_clean_helpers_source =
    \\function clean(value: string): Proof<string, "read_only"> { return value.trim(); }
    \\function relay(value: string): Proof<string, "read_only"> { return clean(value); }
;

test "typed exported helper facts preserve discarded fetch egress" {
    const allocator = testing.allocator;
    const fetch_data = try exportRowForTest(allocator, typed_effect_helpers_source, "fetchData");
    try testing.expect(fetch_data.writes);
    try testing.expect(!fetch_data.readOnly());
    try testing.expect(fetch_data.has_egress);
    try testing.expect(fetch_data.capabilities.contains(.network));

    const clean_row = try exportRowForTest(allocator, typed_effect_helpers_source, "clean");
    try testing.expect(clean_row.readOnly());
    try testing.expect(!clean_row.has_egress);

    var table = try strictHelperCapsules(typed_clean_helpers_source);
    defer table.deinit(allocator);
    const clean_capsule = table.byName("clean") orelse return error.MissingCapsule;
    try testing.expect(clean_capsule.proven.holds(.read_only));
    try testing.expectEqual(@as(usize, 1), clean_capsule.declared.items.len);
    try testing.expectEqualStrings("read_only", clean_capsule.declared.items[0]);
    const relay_capsule = table.byName("relay") orelse return error.MissingCapsule;
    try testing.expect(relay_capsule.proven.holds(.read_only));
}

test "typed declared callback capsules preserve exact effect ceilings" {
    const allocator = testing.allocator;
    const source =
        \\type Text = { text: string };
        \\type NetworkValue = Effects<Text, "network">;
        \\type CryptoValue = Effects<Text, "crypto">;
        \\export function runNetwork(callback: () => NetworkValue): Effects<Text, "network"> {
        \\  return callback();
        \\}
        \\export function runCrypto(callback: () => CryptoValue): Effects<Text, "crypto"> {
        \\  return callback();
        \\}
    ;
    const network = try exportRowForTest(allocator, source, "runNetwork");
    try testing.expect(network.writes);
    try testing.expect(!network.readOnly());
    try testing.expect(network.has_egress);
    try testing.expect(network.capabilities.contains(.network));
    const crypto = try exportRowForTest(allocator, source, "runCrypto");
    try testing.expect(!crypto.writes);
    try testing.expect(crypto.readOnly());
    try testing.expect(!crypto.has_egress);
    try testing.expect(crypto.capabilities.contains(.crypto));

    var table = try strictHelperCapsules(source);
    defer table.deinit(allocator);
    const network_capsule = table.byName("runNetwork") orelse return error.MissingCapsule;
    try testing.expectEqual(@as(usize, 1), network_capsule.effect_declared.items.len);
    try testing.expectEqualStrings("network", network_capsule.effect_declared.items[0]);
    try testing.expectEqual(@as(usize, 1), network_capsule.inferred_caps.count());
    try testing.expect(network_capsule.inferred_caps.contains(.network));
    try testing.expect(!network_capsule.proven.holds(.read_only));
    try testing.expect(network_capsule.effectDischarged());
    const crypto_capsule = table.byName("runCrypto") orelse return error.MissingCapsule;
    try testing.expectEqual(@as(usize, 1), crypto_capsule.effect_declared.items.len);
    try testing.expectEqualStrings("crypto", crypto_capsule.effect_declared.items[0]);
    try testing.expectEqual(@as(usize, 1), crypto_capsule.inferred_caps.count());
    try testing.expect(crypto_capsule.inferred_caps.contains(.crypto));
    try testing.expect(crypto_capsule.proven.holds(.read_only));
    try testing.expect(crypto_capsule.effectDischarged());
}

test "typed file import capsules preserve read_only verdicts" {
    const allocator = testing.allocator;
    const dependency =
        \\import { fetch } from "zttp:fetch";
        \\export function fetchData(): Effects<string, "network" | "runtime_callback"> {
        \\  const response = fetch("https://dependency.effects.example/");
        \\  return "queued";
        \\}
        \\export function clean(value: string): Proof<string, "read_only"> {
        \\  return value.trim();
        \\}
    ;
    const entry =
        \\import { clean, fetchData } from "./b.ts";
        \\function viaImport(): Effects<string, "network" | "runtime_callback"> { return fetchData(); }
        \\function viaClean(value: string): Proof<string, "read_only"> { return clean(value); }
    ;
    var table = try analyzeAcrossFileCapsules(
        allocator,
        dependency,
        entry,
        .with_writes,
        &.{ "clean", "fetchData" },
    );
    defer table.deinit(allocator);
    const via_import = table.byName("viaImport") orelse return error.MissingCapsule;
    try testing.expect(!via_import.proven.holds(.read_only));
    try testing.expectEqual(@as(usize, 2), via_import.effect_declared.items.len);
    try testing.expectEqualStrings("network", via_import.effect_declared.items[0]);
    try testing.expectEqualStrings("runtime_callback", via_import.effect_declared.items[1]);
    // A relative import keeps the conservative full capability set.
    // Its supplied export row still determines read_only.
    try testing.expect(via_import.inferred_caps.eql(effect_inference.CapabilitySet.full));
    try testing.expect(!via_import.effectDischarged());
    const via_clean = table.byName("viaClean") orelse return error.MissingCapsule;
    try testing.expect(via_clean.proven.holds(.read_only));
    try testing.expectEqual(@as(usize, 1), via_clean.declared.items.len);
    try testing.expectEqualStrings("read_only", via_clean.declared.items[0]);
    try testing.expectEqual(@as(usize, 0), via_clean.diagnostics.items.len);
}

// ---------------------------------------------------------------------------
// Strict profile through the production analysis session
// ---------------------------------------------------------------------------

const ExpectedStrictDiagnostic = struct {
    code: []const u8,
    severity: diagnostic_projection_mod.Severity,
    message: []const u8,
    line: u32,
    column: u32,
};

fn expectStrictReport(source: []const u8, expected: []const ExpectedStrictDiagnostic) !void {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    var session: ModuleAnalysisSession = .{};
    try prepareStrictSourceSession(source, "strict-checker.ts", &frontend, &session);
    defer frontend.deinit();
    defer session.deinit();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);

    const diagnostics = resolved.strictDiagnostics();
    try testing.expectEqual(expected.len, diagnostics.len);
    for (diagnostics, expected) |diagnostic, wanted| {
        const projected = diagnostic_projection_mod.project(.strict, diagnostic, resolved.parsed.ir_view) orelse
            return error.NoLocation;
        try testing.expectEqualStrings(wanted.code, projected.code);
        try testing.expectEqual(wanted.severity, projected.severity);
        try testing.expectEqualStrings(wanted.message, projected.message);
        try testing.expectEqual(wanted.line, projected.line);
        try testing.expectEqual(wanted.column, projected.column);
    }
}

test "typed strict report accepts a pure ternary initializer" {
    try expectStrictReport(
        \\function handler(req: Request): Response {
        \\  const x = req.method === "GET" ? 200 : 500;
        \\  return Response.json({ x: x });
        \\}
    , &.{});
}

test "typed strict report accepts reassigned let bindings" {
    try expectStrictReport(
        "function handler(req: Request): Response { let x = 1; x = 2; return Response.json({ x: x }); }",
        &.{},
    );
    try expectStrictReport(
        "export function handler(req: Request): Response { let x = 1; x = 2; return Response.json({ x: x }); }",
        &.{},
    );
}

test "typed strict report accepts a non-boolean comparison" {
    try expectStrictReport(
        "function handler(req: Request): Response { const n = 1; if (n === 1) { return Response.text(\"a\"); } return Response.text(\"b\"); }",
        &.{},
    );
}

test "typed strict report accepts pure composite ternary arms" {
    try expectStrictReport(
        "function handler(req: Request): Response { const x = req.method === \"GET\" ? [req.url, 1] : [req.url, 2]; return Response.json({ x: x }); }",
        &.{},
    );
}

test "typed strict report accepts plain assignment" {
    try expectStrictReport(
        "function handler(req: Request): Response { let n = 0; n = n + 1; return Response.json({ n: n }); }",
        &.{},
    );
}

test "typed strict report accepts one leading object spread" {
    try expectStrictReport(
        "function handler(req: Request): Response { const base = { a: 1 }; const next = { ...base, b: 2 }; return Response.json(next); }",
        &.{},
    );
}

test "typed strict report accepts positional arguments" {
    try expectStrictReport(
        "function send(a: number, b: number): number { return a + b; } function handler(req: Request): Response { return Response.json({ n: send(1, 2) }); }",
        &.{},
    );
}

test "typed strict report accepts a match over the narrowed remainder" {
    try expectStrictReport(
        \\import { match } from "zttp:core";
        \\type C = { kind: "a"; n: number } | { kind: "b" };
        \\function f(c: C): string {
        \\  if (c.kind === "a") { return "a"; }
        \\  return match(c).with({ kind: "b" }, () => "b").exhaustive();
        \\}
        \\function handler(req: Request): Response { return Response.text(f({ kind: "b" })); }
    , &.{});
}

test "typed narrowed match reports only the unreachable removed case" {
    const source =
        \\import { match } from "zttp:core";
        \\type C = { kind: "a"; n: number } | { kind: "b" };
        \\function f(c: C): string {
        \\  if (c.kind === "a") { return "a"; }
        \\  return match(c)
        \\    .with({ kind: "a" }, () => "a")
        \\    .with({ kind: "b" }, () => "b")
        \\    .exhaustive();
        \\}
        \\function handler(req: Request): Response { return Response.text(f({ kind: "b" })); }
    ;
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    var session: ModuleAnalysisSession = .{};
    try prepareStrictSourceSession(source, "strict-checker.ts", &frontend, &session);
    defer frontend.deinit();
    defer session.deinit();
    const resolved = try session.resolvedForReport();
    resolved.dropRepeatsOfTypeErrors();
    try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
    try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);
    const diagnostics = resolved.typeDiagnostics();
    try testing.expectEqual(@as(usize, 1), diagnostics.len);
    const projected = diagnostic_projection_mod.project(.type, diagnostics[0], resolved.parsed.ir_view) orelse
        return error.NoLocation;
    try testing.expectEqualStrings("ZTS216", projected.code);
    try testing.expectEqual(diagnostic_projection_mod.Severity.err, projected.severity);
    try testing.expectEqualStrings("match arm is unreachable", projected.message);
    try testing.expectEqual(@as(u32, 6), projected.line);
    try testing.expectEqual(@as(u32, 10), projected.column);
}

test "typed strict report rejects an unchanged let binding" {
    try expectStrictReport(
        "function handler(req: Request): Response { let x = 1; return Response.json({ x: x }); }",
        &.{.{
            .code = "ZTS604",
            .severity = .err,
            .message = "let binding is never reassigned",
            .line = 1,
            .column = 44,
        }},
    );
}

test "typed strict report rejects mutation of the iterated collection" {
    try expectStrictReport(
        \\function handler(req: Request): Response {
        \\  const xs = [1, 2];
        \\  for (const x of xs) { xs.push(x); }
        \\  return Response.json({ n: xs.length });
        \\}
    , &.{.{
        .code = "ZTS622",
        .severity = .err,
        .message = "the collection being iterated is mutated inside the loop",
        .line = 3,
        .column = 3,
    }});
}

test "typed strict report rejects compound assignment" {
    try expectStrictReport(
        "function handler(req: Request): Response { let n = 0; n += 1; return Response.json({ n: n }); }",
        &.{.{
            .code = "ZTS613",
            .severity = .err,
            .message = "compound assignment is not part of canonical ZigTS",
            .line = 1,
            .column = 57,
        }},
    );
}

test "typed strict report rejects a non-leading object spread" {
    try expectStrictReport(
        "function handler(req: Request): Response { const base = { a: 1 }; const next = { b: 2, ...base }; return Response.json(next); }",
        &.{.{
            .code = "ZTS614",
            .severity = .err,
            .message = "object spread must appear before any explicit keys",
            .line = 1,
            .column = 88,
        }},
    );
}

test "typed strict report checks a ternary in an array spread operand" {
    try expectStrictReport(
        "function pick(n: number): number[] { return [n]; } function handler(req: Request): Response { const a = [...(req.method === \"GET\" ? pick(1) : [])]; return Response.json({ a: a }); }",
        &.{.{
            .code = "ZTS612",
            .severity = .err,
            .message = "a ?: arm must be a pure value; effectful selection uses match or if",
            .line = 1,
            .column = 131,
        }},
    );
}

test "typed strict report accepts a static callback key" {
    try expectStrictReport(
        "function handler(req: Request): Response { const o = { a: 1 }; const r = [1].map((x: number): number => { const k = \"a\"; return o[k]; }); return Response.text(String(r[0])); }",
        &.{},
    );
    try expectStrictReport(
        "function handler(req: Request): Response { const o = { a: 1 }; const k = \"a\"; const value = o[k]; return Response.text(String(value)); }",
        &.{},
    );
}

test "typed strict report rejects a dynamic callback key" {
    try expectStrictReport(
        "function handler(req: Request): Response { const o = { a: 1 }; const r = [1].map((x) => { const k = req.url; return o[k]; }); return Response.text(\"ok\"); }",
        &.{.{
            .code = "ZTS605",
            .severity = .err,
            .message = "dynamic computed property access is not part of strict ZigTS",
            .line = 1,
            .column = 118,
        }},
    );
}

test "typed strict report checks a boolean comparison inside a callback" {
    try expectStrictReport(
        "function thunk(f: () => string): string { return f(); } function handler(req: Request): Response { const r = thunk((): string => { const ready = req.method === \"GET\"; if (ready === false) { return \"no\"; } return \"yes\"; }); return Response.text(r); }",
        &.{.{
            .code = "ZTS620",
            .severity = .err,
            .message = "comparing a boolean against a boolean literal is not canonical ZigTS",
            .line = 1,
            .column = 178,
        }},
    );
}

test "typed parser refuses a nested function declaration at the typed column" {
    const source = "function handler(req: Request): Response { function g() { return 1; } return Response.text(String(g())); }";
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(testing.allocator, testing.allocator, source, "strict-checker.ts");
    defer frontend.deinit();
    const errors = frontend.parserErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("ZTS071", diagnostic_catalog_mod.parserCode(errors[0].kind));
    try testing.expectEqualStrings("a function declaration must be at module level", errors[0].message);
    try testing.expectEqual(@as(u32, 1), errors[0].location.line);
    try testing.expectEqual(@as(u32, 44), errors[0].location.column);
    try testing.expect(frontend.acceptedCapabilities() == null);
}

// ---------------------------------------------------------------------------
// Handler verifier through the strict production session
// ---------------------------------------------------------------------------

const StrictVerifierFixture = struct {
    frontend: source_frontend_mod.DirectCheckSource = undefined,
    session: ModuleAnalysisSession = .{},

    fn init(self: *StrictVerifierFixture, source: []const u8) !void {
        const allocator = testing.allocator;
        try self.frontend.initCompileInPlace(allocator, allocator, source, "handler-verifier.ts");
        errdefer self.frontend.deinit();
        const accepted = self.frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;
        var parsed = ParsedModule.fromAdmittedParser(
            &self.frontend.parser,
            accepted.root,
            accepted.atoms,
            "handler-verifier.ts",
        );
        parsed.scopes = &self.frontend.parser.scopes;
        try self.session.initFull(allocator, parsed, .{
            .source_types = .{ .direct = "handler-verifier.ts" },
            .strict = true,
            .select_verifier = true,
        });
        errdefer self.session.deinit();
        try self.session.complete();

        const resolved = try self.session.resolvedForReport();
        resolved.dropRepeatsOfTypeErrors();
        try testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
        try testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
        try testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);

        const handler = handler_function_mod.findHandlerFunction(
            resolved.parsed.ir_view,
            resolved.parsed.root,
        ) orelse return error.HandlerNotFound;
        try self.session.prepareChecked(handler, .{ .module_facts = try self.session.facts() });
        _ = try self.session.runVerifier(handler);
    }

    fn deinit(self: *StrictVerifierFixture) void {
        self.session.deinit();
        self.frontend.deinit();
    }

    fn diagnostics(self: *StrictVerifierFixture) ![]const handler_verifier_mod.Diagnostic {
        const checked = self.session.checkedModule() orelse return error.AnalysisPassUnavailable;
        return checked.verifierDiagnostics();
    }

    fn hasModuleMutation(self: *StrictVerifierFixture) !bool {
        const checked = self.session.checkedModule() orelse return error.AnalysisPassUnavailable;
        return checked.verifier.has_module_mutation;
    }

    fn hasUnresolvedDispatch(self: *StrictVerifierFixture) !bool {
        const checked = self.session.checkedModule() orelse return error.AnalysisPassUnavailable;
        return checked.verifier.unresolved_route_dispatch;
    }
};

const ExpectedVerifierDiagnostic = struct {
    kind: handler_verifier_mod.DiagnosticKind,
    severity: handler_verifier_mod.Severity,
    line: u32,
    column: u32,
    route_root: bool,
};

fn expectVerifierDiagnostics(
    fixture: *StrictVerifierFixture,
    expected: []const ExpectedVerifierDiagnostic,
) !void {
    const diagnostics = try fixture.diagnostics();
    try testing.expectEqual(expected.len, diagnostics.len);
    const resolved = try fixture.session.resolvedForReport();
    for (diagnostics, expected) |diagnostic, wanted| {
        try testing.expectEqual(wanted.kind, diagnostic.kind);
        try testing.expectEqual(wanted.severity, diagnostic.severity);
        try testing.expectEqual(wanted.route_root, diagnostic.route_root);
        const location = resolved.parsed.ir_view.getLoc(diagnostic.node) orelse return error.NoLocation;
        try testing.expectEqual(wanted.line, location.line);
        try testing.expectEqual(wanted.column, location.column);
    }
}

fn expectStrictVerifierSource(
    source: []const u8,
    expected: []const ExpectedVerifierDiagnostic,
) !void {
    var fixture: StrictVerifierFixture = .{};
    try fixture.init(source);
    defer fixture.deinit();
    try expectVerifierDiagnostics(&fixture, expected);
}

test "typed handler verifier reports an unchecked Result and accepts its guard" {
    var unsafe: StrictVerifierFixture = .{};
    try unsafe.init(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  return Response.text(String(result.value));
        \\}
    );
    defer unsafe.deinit();
    try expectVerifierDiagnostics(&unsafe, &.{.{
        .kind = .unchecked_result_value,
        .severity = .err,
        .line = 4,
        .column = 37,
        .route_root = false,
    }});

    var guarded: StrictVerifierFixture = .{};
    try guarded.init(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (!result.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text(String(result.value));
        \\}
    );
    defer guarded.deinit();
    try expectVerifierDiagnostics(&guarded, &.{});
}

test "typed handler verifier reports only the unguarded array element read" {
    var unsafe: StrictVerifierFixture = .{};
    try unsafe.init(
        \\import { escapeHtml } from "zttp:text";
        \\import { urlEncode } from "zttp:url";
        \\export function handler(req: Request): Proof<Response, "result_safe"> {
        \\  const rows: { label: string }[] = [{ label: escapeHtml(req.method) }];
        \\  return Response.text(urlEncode(String(rows[0].label)));
        \\}
    );
    defer unsafe.deinit();
    try expectVerifierDiagnostics(&unsafe, &.{.{
        .kind = .unchecked_optional_access,
        .severity = .err,
        .line = 5,
        .column = 48,
        .route_root = false,
    }});

    var guarded: StrictVerifierFixture = .{};
    try guarded.init(
        \\import { escapeHtml } from "zttp:text";
        \\import { urlEncode } from "zttp:url";
        \\export function handler(req: Request): Proof<Response, "result_safe"> {
        \\  const rows: { label: string }[] = [{ label: escapeHtml(req.method) }];
        \\  const row = rows[0];
        \\  if (row === undefined) { return Response.text(""); }
        \\  return Response.text(urlEncode(row.label));
        \\}
    );
    defer guarded.deinit();
    try expectVerifierDiagnostics(&guarded, &.{});
}

test "typed handler verifier checks a direct optional module read and its guard" {
    try expectStrictVerifierSource(
        \\import { env } from "zttp:env";
        \\export function handler(req: Request): Response {
        \\  const value = env("HOME");
        \\  return Response.json({ length: value.length });
        \\}
    , &.{.{
        .kind = .unchecked_optional_access,
        .severity = .err,
        .line = 4,
        .column = 39,
        .route_root = false,
    }});
    try expectStrictVerifierSource(
        \\import { env } from "zttp:env";
        \\export function handler(req: Request): Response {
        \\  const value = env("HOME");
        \\  if (value === undefined) { return Response.text("missing"); }
        \\  return Response.json({ length: value.length });
        \\}
    , &.{});
}

test "typed handler verifier keeps Result guards inside their control-flow scope" {
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  const flag = req.method === "GET";
        \\  if (flag) {
        \\    if (!result.ok) { return Response.text("no"); }
        \\  }
        \\  return Response.text(String(result.value));
        \\}
    , &.{.{
        .kind = .unchecked_result_value,
        .severity = .err,
        .line = 8,
        .column = 37,
        .route_root = false,
    }});
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (req.method === "GET") { if (!result.ok) { return Response.text("no"); } }
        \\  return Response.text(String(result.value));
        \\}
    , &.{.{
        .kind = .unchecked_result_value,
        .severity = .err,
        .line = 5,
        .column = 37,
        .route_root = false,
    }});
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (!result.ok) { return Response.text("no"); }
        \\  return Response.text(String(result.value));
        \\}
    , &.{});
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (req.method === "GET") {
        \\    if (!result.ok) { return Response.text("no"); }
        \\    return Response.text(String(result.value));
        \\  }
        \\  return Response.text("other");
        \\}
    , &.{});
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (result.ok) { return Response.text(String(result.value)); }
        \\  return Response.text("no");
        \\}
    , &.{});
}

test "typed handler verifier keeps optional guards inside their control-flow scope" {
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\export function handler(req: Request): Response {
        \\  const value = cacheGet("items", "key");
        \\  if (value === undefined) { return Response.text("none"); }
        \\  return Response.text(String(value.length));
        \\}
    , &.{});
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\export function handler(req: Request): Response {
        \\  const value = cacheGet("items", "key");
        \\  if (req.method === "GET") {
        \\    if (value === undefined) { return Response.text("none"); }
        \\  }
        \\  return Response.text(String(value.length));
        \\}
    , &.{.{
        .kind = .unchecked_optional_access,
        .severity = .err,
        .line = 7,
        .column = 36,
        .route_root = false,
    }});
}

test "typed handler verifier refuses an optional that a loop body re-assigns" {
    // The body runs again with the value that it assigned, so the check made
    // before the loop does not hold at its top.
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\function describe(x: string | undefined): string { return x ?? "none"; }
        \\export function handler(req: Request): Response {
        \\  let v = cacheGet("items", "k");
        \\  if (v === undefined) { return Response.text("no"); }
        \\  for (const _x of [1, 2]) {
        \\    if (describe(v) === "x") { return Response.text("x"); }
        \\    v = cacheGet("items", "k2");
        \\  }
        \\  return Response.text("done");
        \\}
    , &.{.{ .kind = .unchecked_optional_use, .severity = .err, .line = 7, .column = 18, .route_root = false }});
    // The body checks the new value before it uses it.
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\function describe(x: string | undefined): string { return x ?? "none"; }
        \\export function handler(req: Request): Response {
        \\  let v = cacheGet("items", "k");
        \\  if (v === undefined) { return Response.text("no"); }
        \\  for (const _x of [1, 2]) {
        \\    v = cacheGet("items", "k2");
        \\    if (v === undefined) { return Response.text("no"); }
        \\    if (describe(v) === "x") { return Response.text("x"); }
        \\  }
        \\  return Response.text("done");
        \\}
    , &.{});
    // The body never assigns the optional, so the check still holds.
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\function describe(x: string | undefined): string { return x ?? "none"; }
        \\export function handler(req: Request): Response {
        \\  let v = cacheGet("items", "k");
        \\  v = "x";
        \\  for (const _x of [1, 2]) {
        \\    if (describe(v) === "x") { return Response.text("x"); }
        \\  }
        \\  return Response.text("done");
        \\}
    , &.{});
}

test "typed handler verifier voids a guard whose condition calls a writer of the name" {
    try expectStrictVerifierSource(
        \\import { assert } from "zttp:core";
        \\let current: string | undefined = "a";
        \\function clear(): boolean { current = undefined; return true; }
        \\export function handler(req: Request): Proof<Response, "optional_safe"> {
        \\  if (current !== undefined && clear()) { return Response.json({ n: current.length }); }
        \\  assert(current !== undefined && clear());
        \\  return Response.json({ n: current.length });
        \\}
    , &.{
        .{ .kind = .module_scope_mutation, .severity = .warning, .line = 3, .column = 37, .route_root = false },
        .{ .kind = .unchecked_optional_access, .severity = .err, .line = 5, .column = 76, .route_root = false },
        .{ .kind = .unchecked_optional_access, .severity = .err, .line = 7, .column = 36, .route_root = false },
    });
}

test "typed handler verifier keeps the check of a local name across a call that writes a module-level name" {
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\let calls: number = 0;
        \\function count(): undefined { calls = calls + 1; }
        \\export function handler(req: Request): Proof<Response, "optional_safe"> {
        \\  const item = cacheGet("items", "k");
        \\  if (item === undefined) { return Response.text("none"); }
        \\  count();
        \\  return Response.json({ item: item, size: item.length });
        \\}
    , &.{.{ .kind = .module_scope_mutation, .severity = .warning, .line = 3, .column = 37, .route_root = false }});
}

test "typed handler verifier accepts an optional that a typeof test proves present" {
    try expectStrictVerifierSource(
        \\export function handler(req: Request): Proof<Response, "optional_safe"> {
        \\  const tenant = req.headers.get("x-tenant");
        \\  if (typeof tenant === "string") { return Response.json({ size: tenant.length }); }
        \\  const agent = req.headers.get("user-agent");
        \\  if (typeof agent === "undefined") { return Response.text("none"); }
        \\  return Response.json({ size: agent.length });
        \\}
    , &.{});
}

test "typed handler verifier reports both Result reassignment errors" {
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  let result = jwtVerify("token", "key");
        \\  if (!result.ok) { return Response.text("no"); }
        \\  result = jwtVerify("other", "key");
        \\  return Response.text(String(result.value));
        \\}
    , &.{
        .{ .kind = .unchecked_result_value, .severity = .err, .line = 5, .column = 3, .route_root = false },
        .{ .kind = .unchecked_result_value, .severity = .err, .line = 5, .column = 21, .route_root = false },
    });
    try expectStrictVerifierSource(
        \\import { jwtVerify } from "zttp:auth";
        \\export function handler(req: Request): Response {
        \\  let result = jwtVerify("token", "key");
        \\  if (!result.ok) { return Response.text("no"); }
        \\  if (req.method === "GET") { result = jwtVerify("other", "key"); }
        \\  return Response.text(String(result.value));
        \\}
    , &.{
        .{ .kind = .unchecked_result_value, .severity = .err, .line = 5, .column = 31, .route_root = false },
        .{ .kind = .unchecked_result_value, .severity = .err, .line = 5, .column = 49, .route_root = false },
    });
}

test "typed handler verifier tracks an optional binding across assignments" {
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\export function handler(req: Request): Response {
        \\  let value = cacheGet("items", "key");
        \\  value = "x";
        \\  value = cacheGet("items", "other");
        \\  return Response.text(String(value.length));
        \\}
    , &.{.{ .kind = .unchecked_optional_access, .severity = .err, .line = 6, .column = 36, .route_root = false }});
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\export function handler(req: Request): Response {
        \\  let value = cacheGet("items", "key");
        \\  value = "x";
        \\  return Response.text(String(value.length));
        \\}
    , &.{});
    try expectStrictVerifierSource(
        \\import { cacheGet } from "zttp:cache";
        \\export function handler(req: Request): Response {
        \\  let value = cacheGet("items", "key");
        \\  if (req.method === "GET") { value = "x"; }
        \\  return Response.text(String(value.length));
        \\}
    , &.{.{ .kind = .unchecked_optional_access, .severity = .err, .line = 5, .column = 36, .route_root = false }});
}

test "typed handler verifier marks direct handler return and state diagnostics" {
    var missing_return: StrictVerifierFixture = .{};
    try missing_return.init(
        \\export function handler(req: Request): Response {
        \\  if (req.method === "GET") { return Response.text("ok"); }
        \\}
    );
    defer missing_return.deinit();
    try expectVerifierDiagnostics(&missing_return, &.{.{
        .kind = .missing_return_path,
        .severity = .err,
        .line = 1,
        .column = 24,
        .route_root = false,
    }});

    var state_write: StrictVerifierFixture = .{};
    try state_write.init(
        \\let counter = 0;
        \\export function handler(req: Request): Response {
        \\  counter = counter + 1;
        \\  return Response.json({ counter: counter });
        \\}
    );
    defer state_write.deinit();
    try expectVerifierDiagnostics(&state_write, &.{.{
        .kind = .module_scope_mutation,
        .severity = .err,
        .line = 3,
        .column = 11,
        .route_root = false,
    }});
    try testing.expect(try state_write.hasModuleMutation());
}

test "typed handler verifier accepts an exhaustive literal match" {
    var fixture: StrictVerifierFixture = .{};
    try fixture.init(
        \\import { match } from "zttp:core";
        \\const value: "a" | "b" = "a";
        \\export function handler(req: Request): Response {
        \\  const out = match(value)
        \\    .with("a", () => 1)
        \\    .with("b", () => 2)
        \\    .exhaustive();
        \\  return Response.json({ out: out });
        \\}
    );
    defer fixture.deinit();
    try expectVerifierDiagnostics(&fixture, &.{});
}

test "property diagnostics omit handler witnesses for a route Result read" {
    const allocator = testing.allocator;
    var fixture: StrictVerifierFixture = .{};
    try fixture.init(
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  const result = jwtVerify("route-token", "test-key");
        \\  return Response.json({ value: result.value });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const own = jwtVerify("handler-token", "test-key");
        \\  if (!own.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer fixture.deinit();
    try expectVerifierDiagnostics(&fixture, &.{.{
        .kind = .unchecked_result_value,
        .severity = .err,
        .line = 5,
        .column = 39,
        .route_root = true,
    }});

    const diagnostics = try fixture.diagnostics();
    try testing.expectEqualStrings("zttp:auth", diagnostics[0].source_module orelse return error.NoStubSource);
    try testing.expectEqualStrings("jwtVerify", diagnostics[0].source_func orelse return error.NoStubSource);
    const parsed = (try fixture.session.resolvedForReport()).parsed;
    var violations: std.ArrayList(property_diagnostics_mod.PropertyViolation) = .empty;
    defer violations.deinit(allocator);
    try property_diagnostics_mod.collectVerifierViolations(allocator, &violations, diagnostics, parsed.ir_view);

    const handler = handler_function_mod.findHandlerFunction(parsed.ir_view, parsed.root) orelse return error.HandlerNotFound;
    var generator = path_generator_mod.PathGenerator.init(allocator, parsed.ir_view, parsed.atoms, try fixture.session.pathEffectFacts());
    defer generator.deinit();
    try generator.generate(handler);
    const handler_tests = generator.getHandlerTests();
    try testing.expect(handler_tests.len > 0);
    try testing.expectEqual(@as(?u16, 401), handler_tests[0].expected_status.knownValue());
    try testing.expectEqual(@as(usize, 1), handler_tests[0].io_stubs.items.len);
    const failure = handler_tests[0].io_stubs.items[0];
    try testing.expectEqualStrings("auth", failure.module);
    try testing.expectEqualStrings("jwtVerify", failure.func);
    try testing.expectEqualStrings("{\"ok\":false,\"error\":\"test-error\"}", failure.result_json);
    try testing.expectEqualStrings("lit:handler-token|lit:test-key", failure.arg_signature orelse return error.NoStubArguments);
    property_diagnostics_mod.fillVerifierCounterexamples(violations.items, handler_tests);

    try testing.expectEqual(@as(usize, 1), violations.items.len);
    const violation = violations.items[0];
    try testing.expectEqual(.result_unsafe, violation.kind);
    try testing.expectEqual(@as(u32, 5), violation.loc_line);
    try testing.expectEqual(@as(u32, 39), violation.loc_col);
    try testing.expectEqual(@as(?usize, null), violation.counterexample_index);
    try testing.expectEqual(@as(?[]const u8, null), violation.counterexample_name);
    try testing.expectEqual(@as(?[]const u8, null), violation.source_module);
    try testing.expectEqual(@as(?[]const u8, null), violation.source_func);
}

test "typed handler verifier marks diagnostics from route roots" {
    var missing_return: StrictVerifierFixture = .{};
    try missing_return.init(
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  if (req.method === "GET") { return Response.text("ok"); }
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer missing_return.deinit();
    try expectVerifierDiagnostics(&missing_return, &.{.{
        .kind = .missing_return_path,
        .severity = .err,
        .line = 2,
        .column = 15,
        .route_root = true,
    }});

    var result_read: StrictVerifierFixture = .{};
    try result_read.init(
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  return Response.json({ value: result.value });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer result_read.deinit();
    try expectVerifierDiagnostics(&result_read, &.{.{
        .kind = .unchecked_result_value,
        .severity = .err,
        .line = 5,
        .column = 39,
        .route_root = true,
    }});

    var guarded_result: StrictVerifierFixture = .{};
    try guarded_result.init(
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  const result = jwtVerify("token", "key");
        \\  if (!result.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.json({ value: result.value });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer guarded_result.deinit();
    try expectVerifierDiagnostics(&guarded_result, &.{});
    try testing.expect(!try guarded_result.hasUnresolvedDispatch());

    var optional_read: StrictVerifierFixture = .{};
    try optional_read.init(
        \\import { env } from "zttp:env";
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  const value = env("HOME");
        \\  return Response.json({ length: value.length });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer optional_read.deinit();
    try expectVerifierDiagnostics(&optional_read, &.{.{
        .kind = .unchecked_optional_access,
        .severity = .err,
        .line = 5,
        .column = 39,
        .route_root = true,
    }});

    var guarded_optional: StrictVerifierFixture = .{};
    try guarded_optional.init(
        \\import { env } from "zttp:env";
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response {
        \\  const value = env("HOME");
        \\  if (value === undefined) { return Response.text("missing"); }
        \\  return Response.json({ length: value.length });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer guarded_optional.deinit();
    try expectVerifierDiagnostics(&guarded_optional, &.{});
    try testing.expect(!try guarded_optional.hasUnresolvedDispatch());

    var state_write: StrictVerifierFixture = .{};
    try state_write.init(
        \\import { routerMatch } from "zttp:router";
        \\let counter = 0;
        \\function route(req: Request): Response {
        \\  counter = counter + 1;
        \\  return Response.json({ counter: counter });
        \\}
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer state_write.deinit();
    try expectVerifierDiagnostics(&state_write, &.{.{
        .kind = .module_scope_mutation,
        .severity = .err,
        .line = 4,
        .column = 11,
        .route_root = true,
    }});
    try testing.expect(try state_write.hasModuleMutation());

    var clean: StrictVerifierFixture = .{};
    try clean.init(
        \\import { routerMatch } from "zttp:router";
        \\function route(req: Request): Response { return Response.text("ok"); }
        \\const routes = { "GET /": route };
        \\export function handler(req: Request): Response {
        \\  const found = routerMatch(routes, req);
        \\  if (found !== undefined) { return found.handler(req); }
        \\  return Response.text("not found", { status: 404 });
        \\}
    );
    defer clean.deinit();
    try expectVerifierDiagnostics(&clean, &.{});
    try testing.expect(!try clean.hasModuleMutation());
    try testing.expect(!try clean.hasUnresolvedDispatch());
}

// ---------------------------------------------------------------------------
// One Response status rule (OF-U4): `literal_node.zig` answers it for the
// contract, the handler analyzer, the path generator, and the type checker.
// ---------------------------------------------------------------------------

fn routeSourceWithInit(comptime prelude: []const u8, comptime init_text: []const u8) []const u8 {
    return "import { routerMatch } from \"zttp:router\";\n" ++ prelude ++
        "\nfunction create(req: Request): Response { return Response.json({ ok: true }, " ++ init_text ++ "); }\n" ++
        "const routes = { \"POST /a\": create };\n" ++
        "function handler(req: Request): Response {\n" ++
        "  const found = routerMatch(routes, req);\n" ++
        "  if (found !== undefined) { return found.handler(req); }\n" ++
        "  return Response.text(\"not found\", { status: 404 });\n}\n";
}

fn expectRouteStatus(source: []const u8, expected: ?u16) !void {
    var contract = try extractContract(testing.allocator, source, "route-status.ts", .{ .strict = false });
    defer contract.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), contract.api.routes.items.len);
    const route = contract.api.routes.items[0];
    try testing.expectEqual(@as(usize, 1), route.responses.items.len);
    try testing.expectEqual(expected, route.responses.items[0].status);
}

test "contract status: a const that names the status is recorded" {
    try expectRouteStatus(comptime routeSourceWithInit("const CREATED = 201;", "{ status: CREATED }"), 201);
}

test "contract status: a status after a spread of a const record is recorded" {
    try expectRouteStatus(comptime routeSourceWithInit("const BASE = { status: 404 };", "{ ...BASE, status: 201 }"), 201);
}

test "contract status: a spread with no later status leaves the status unrecorded" {
    try expectRouteStatus(comptime routeSourceWithInit("const BASE = { status: 404 };", "{ ...BASE }"), null);
}

test "contract status: an init with no status records 200" {
    try expectRouteStatus(comptime routeSourceWithInit("", "{}"), 200);
}

/// analyzer finds no pattern.
fn firstPatternStatus(source: []const u8) !?u16 {
    const allocator = testing.allocator;
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    const root = try parser.parse();

    var analysis: ModuleAnalysisSession = .{};
    try analysis.initContractOnly(
        allocator,
        ParsedModule.fromAdmittedParser(&parser, root, &atoms, "/app/handler-analyzer-status.ts"),
        .{},
    );
    defer analysis.deinit();
    try analysis.complete();

    const ir_view = analysis.parsed.ir_view;
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;
    var analyzer = handler_analyzer_mod.HandlerAnalyzer.init(allocator, ir_view, &atoms);
    defer analyzer.deinit();

    const dispatch = (try analyzer.analyze(handler_fn)) orelse return null;
    defer {
        dispatch.deinit();
        allocator.destroy(dispatch);
    }
    return dispatch.patterns[0].status;
}

fn analyzerSource(comptime prelude: []const u8, comptime init_text: []const u8) []const u8 {
    return prelude ++
        "\nfunction handler(request: Request): Response {\n" ++
        "  const url = request.url;\n" ++
        "  if (url === \"/api/a\") { return Response.json({ a: 1 }, " ++ init_text ++ "); }\n" ++
        "  return Response.text(\"nf\", { status: 404 });\n}\n";
}

test "HandlerAnalyzer status: a const that names the status is read" {
    try testing.expectEqual(@as(?u16, 201), try firstPatternStatus(comptime analyzerSource("const CREATED = 201;", "{ status: CREATED }")));
}

test "HandlerAnalyzer status: a literal status is read" {
    try testing.expectEqual(@as(?u16, 404), try firstPatternStatus(comptime analyzerSource("", "{ status: 404 }")));
}

test "HandlerAnalyzer status: an init with no status is 200" {
    try testing.expectEqual(@as(?u16, 200), try firstPatternStatus(comptime analyzerSource("", "{}")));
}

test "HandlerAnalyzer status: a const init gives no static pattern" {
    try testing.expectEqual(@as(?u16, null), try firstPatternStatus(comptime analyzerSource("const BASE_INIT = { status: 404 };", "BASE_INIT")));
}

test "HandlerAnalyzer status: a spread init gives no static pattern" {
    try testing.expectEqual(@as(?u16, null), try firstPatternStatus(comptime analyzerSource("const BASE = { status: 404 };", "{ ...BASE }")));
}

test "HandlerAnalyzer status: a status outside 100 to 599 gives no static pattern" {
    try testing.expectEqual(@as(?u16, null), try firstPatternStatus(comptime analyzerSource("", "{ status: 700 }")));
}

test "response status: 700 in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.json({ ok: true }, { status: 700 }); }
    , "status must be an integer from 100 to 599");
}

test "response status: 99 in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.text("x", { status: 99 }); }
    , "status must be an integer from 100 to 599");
}

test "response status: -1 in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html("<p>x</p>", { status: -1 }); }
    , "status must be an integer from 100 to 599");
}

test "response status: 70000 in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.rawJson("{}", { status: 70000 }); }
    , "status must be an integer from 100 to 599");
}

test "response status: a float in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.json({ ok: true }, { status: 200.5 }); }
    , "status must be an integer from 100 to 599");
}

test "response status: a const that names 700 is ZTS203" {
    try expectOneArgMismatch(
        \\const S = 700;
        \\function handler(req: Request): Response { return Response.json({ ok: true }, { status: S }); }
    , "status must be an integer from 100 to 599");
}

test "response status: a redirect status of 700 is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.redirect("/next", 700); }
    , "status must be an integer from 100 to 599");
}

test "response status: 100, 200, 599, a parameter, and redirect 301 are accepted" {
    try expectNoTypeDiagnostic(
        \\function a(req: Request): Response { return Response.json({ ok: true }, { status: 100 }); }
        \\function b(req: Request): Response { return Response.json({ ok: true }, { status: 200 }); }
        \\function c(req: Request): Response { return Response.json({ ok: true }, { status: 599 }); }
        \\function d(n: number): Response { return Response.json({ ok: true }, { status: n }); }
        \\function e(req: Request): Response { return Response.redirect("/next", 301); }
    );
}

test "response status: 600 in an init literal is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.json({ ok: true }, { status: 600 }); }
    , "status must be an integer from 100 to 599");
}

test "request readers: the value of requestText is a string after the failure guard" {
    try expectOneMismatch(
        \\function handler(req: Request): Response {
        \\  const body = requestText(req);
        \\  if (!body.ok) { return Response.text("bad", { status: 400 }); }
        \\  const n: number = body.value;
        \\  return Response.text("ok");
        \\}
    , "type 'string' is not assignable to type 'number'");
}

test "request readers: a string parameter accepts the value of requestText" {
    try expectNoTypeDiagnostic(
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\schemaCompile("item", "{\"type\":\"object\"}");
        \\function handler(req: Request): Response {
        \\  const body = requestText(req);
        \\  if (!body.ok) { return Response.text("bad", { status: 400 }); }
        \\  const checked = validateJson("item", body.value);
        \\  if (!checked.ok) { return Response.text("bad", { status: 400 }); }
        \\  return Response.text("ok");
        \\}
    );
}

test "html node: a value that is not a tag as the first argument of h is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  return Response.html(renderToString(h(req, "authorization", "")));
        \\}
    , "h argument 1 must be a tag name or a component function, got 'Request'");
}

test "html node: a tag that may be undefined is ZTS203" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  return Response.html(renderToString(h(req.headers.get("x-tag"), {})));
        \\}
    , "h argument 1 must be a tag name or a component function, got 'string | undefined'");
}

test "html node: h with no argument is ZTS202" {
    try expectOneCountMismatch(
        \\function handler(req: Request): Response { return Response.html(renderToString(h())); }
    , "h takes at least 1 argument(s), got 0");
}

test "html node: a string parameter refuses the result of h" {
    try expectOneArgMismatch(
        \\function shout(s: string): string { return s.toUpperCase(); }
        \\function handler(req: Request): Response { return Response.text(shout(h("p", {}, "x"))); }
    , "argument type does not match parameter type: expected string, got HTML node");
}

test "html node: Response.html refuses the result of h" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(h("p", {}, "x")); }
    , "Response.html body must be a string, got 'HTML node'");
}

test "html node: tags, component functions, nested nodes, and lists of nodes are accepted" {
    try expectNoTypeDiagnostic(
        \\function title(props: unknown): unknown { return h("h1", null, "Title"); }
        \\function row(name: string): unknown { return h("li", { class: "row" }, name, 1); }
        \\function handler(req: Request): Response {
        \\  const names = ["a", "b"];
        \\  const tag: "p" | "div" = names.length > 1 ? "p" : "div";
        \\  const note = names.length > 1 ? h("p", {}, "many") : "few";
        \\  const items = names.map((name) => h("li", {}, name));
        \\  const page = h("main", {}, h(title, {}), h(tag, {}, note), h("ul", {}, items, names.map(row)));
        \\  return Response.html(renderToString(page));
        \\}
    );
}

test "html node: Response.json refuses the result of h with ZTS213" {
    try expectOneUnencodablePayload(
        \\function handler(req: Request): Response { return Response.json({ page: h("p", {}, "x") }); }
    , "Response.json cannot encode this payload: HTML node is not a JSON value");
}

test "html node: a file with five hundred JSON.stringify calls stays under the type pool limit" {
    const allocator = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (0..500) |i| {
        const function = try allocator.print("function f{d}(): string {{ return JSON.stringify({{ a{d}: 1, b{d}: {{ c{d}: 2, d{d}: {{ e{d}: 3, f{d}: 4 }} }}, g{d}: 5, h{d}: {{ i{d}: 6, j{d}: 7 }} }}); }}\n", .{ i, i, i, i, i, i, i, i, i, i, i });
        defer allocator.free(function);
        try source.appendSlice(allocator, function);
    }
    try source.appendSlice(allocator, "function handler(req: Request): Response { return Response.text(f0()); }\n");
    try expectNoTypeDiagnostic(source.items);
}

test "html node: String refuses the result of h and accepts a value with no known type" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(String(h("p", {}, "x"))); }
    , "String argument 1 must be a value that is not an HTML node, got 'HTML node'");
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  const page = h("p", {}, "x");
        \\  const shown = req.method === "GET" ? page : "none";
        \\  return Response.html(String(shown));
        \\}
    , "String argument 1 must be a value that is not an HTML node, got 'HTML node | \"none\"'");
    try expectOneMismatch(
        \\function g(v) { const n: number = String(v); return n; }
        \\function handler(req: Request): Response { return Response.text("ok"); }
    , "type 'string' is not assignable to type 'number'");
}

test "html node: join refuses a list of nodes" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response {
        \\  return Response.html(["a", "b"].map((name) => h("li", {}, name)).join(""));
        \\}
    , "`join` takes an array of strings");
}

test "html node: h refuses a node as the attributes" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(renderToString(h("div", h("p", {}, "x")))); }
    , "h argument 2 must be a record of attributes or null, got 'HTML node'");
}

test "html node: h refuses attributes that the runtime drops" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(renderToString(h("p", "text"))); }
    , "h argument 2 must be a record of attributes or null, got 'string'");
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(renderToString(h("ul", ["a"]))); }
    , "h argument 2 must be a record of attributes or null, got '\"a\"[]'");
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.html(renderToString(h("p", req.headers.get("x-a")))); }
    , "h argument 2 must be a record of attributes or null, got 'string | undefined'");
}

test "html node: h accepts a record, null, a union, and an intersection as the attributes" {
    try expectNoTypeDiagnostic(
        \\type Attributes = { class: string; hidden?: boolean };
        \\type Named = { id: string };
        \\function both(attributes: Attributes & Named): unknown { return h("p", attributes); }
        \\function item(props: { name: string }): unknown { return h("li", null, props.name); }
        \\function box(attributes: Attributes | null): string { return renderToString(h("div", attributes, "x")); }
        \\function handler(req: Request): Response {
        \\  const base: Attributes = { class: "a" };
        \\  const chosen = req.method === "GET" ? base : { id: "b" };
        \\  return Response.html([box(null), renderToString(h("ul", chosen, h(item, { name: "x" })))].join(""));
        \\}
    );
}

test "html node: the headers of a response refuse a node" {
    try expectOneArgMismatch(
        \\function handler(req: Request): Response { return Response.text("ok", { headers: h("p", {}) }); }
    , "Response.text init member 'headers' must be a record of string members, got 'HTML node'");
}

test "html node: a record type with optional members only refuses a node" {
    try expectOneMismatch(
        \\type Options = { method?: string };
        \\function handler(req: Request): Response {
        \\  const options: Options = h("p", {});
        \\  return Response.text("ok");
        \\}
    , "type 'HTML node' is not assignable to type '{ method?: string }'");
}

test "html node: a tag that is a string or a component function is accepted" {
    try expectNoTypeDiagnostic(
        \\function title(props: unknown): unknown { return h("h1", null, "Title"); }
        \\function handler(req: Request): Response {
        \\  const tag = req.method === "GET" ? title : "p";
        \\  return Response.html(renderToString(h("main", {}, h(tag, {}), title(null))));
        \\}
    );
}

test "html node: an array literal of nodes accepts another node" {
    try expectNoTypeDiagnostic(
        \\function handler(req: Request): Response {
        \\  const nodes = [h("i", {}), h("i", {})];
        \\  nodes.push(h("i", {}));
        \\  return Response.html(renderToString(h("p", {}, nodes)));
        \\}
    );
}
