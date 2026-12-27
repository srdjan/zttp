//! Typed pipeline phases for the zts compiler (WS2).
//!
//! Threads three phase wrappers across compilation:
//!
//!   ParsedModule    — IR is built; nothing has been checked yet.
//!   ResolvedModule  — Boolean and (optional) type checks have run.
//!   CheckedModule   - Handler verification and flow analysis can run independently.
//!
//! Each wrapper owns its pass structs by value (so a single `deinit()` cleans up
//! everything the wrapper added) and exposes diagnostics through accessors.
//! `CheckedModule` borrows `*const ResolvedModule` because `HandlerVerifier`
//! holds a pointer back to the `TypeChecker` and the borrow keeps that target
//! address stable in caller storage.
//! `ModuleAnalysisSession` owns these wrappers for one complete module analysis.
//! Its profiles preserve the different full, contract-only, and sound paths.
//!
//! Pass-ordering invariants ("type-check before flow-check", "resolve before
//! check") are encoded in the function signatures. `CheckedModule.init` only
//! accepts a `ResolvedModule`, never a `ParsedModule`. Construction of `ParsedModule` is
//! still permissive in this phase (`fromExisting`) — gating that constructor is
//! WS5 work. A fourth `LoweredModule` phase is intentionally not added: it would
//! need `precompile.zig`'s codegen-bearing orchestrator to migrate here first,
//! and introducing the type before it has a real producer would ship dead API.
//!
//! That migration was planned and then DECLINED, so this is a settled decision
//! rather than pending work. It had no performance or correctness justification
//! — `PathGenerator` and `FlowChecker` were measured constructing once per
//! compile, not twice — and the split it required is real: production code in
//! this file performs zero file, process, or libc IO, while `precompile.zig`
//! carries 148 such references, so the orchestration cannot move without
//! drawing a boundary that does not exist today. Revisit only with a concrete
//! consumer for a fourth phase, such as a build cache or an incremental
//! compile. See `pre-rebase:docs/archive/plans/2026-07-30-007-lowered-module-plan.md`.

const std = @import("std");

const parser_mod = @import("zts-engine").parser;
const bool_checker_mod = @import("bool_checker.zig");
const type_checker_mod = @import("type_checker.zig");
const strict_checker_mod = @import("strict_checker.zig");
const handler_verifier_mod = @import("handler_verifier.zig");
const handler_function_mod = @import("handler_function.zig");
const flow_checker_mod = @import("flow_checker.zig");
const module_facts_mod = @import("module_facts.zig");
const context_mod = @import("zts-engine").context;
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");
const import_signatures_mod = @import("import_signatures.zig");
const guard_catalog = @import("zts-base").guard_catalog;
const modules_mod = @import("zts-engine").modules;
const module_types_mod = @import("module_types.zig");
const abi_types_mod = @import("abi_types.zig");
const ir_mod = @import("zts-engine").parser.ir;
const handler_contract_mod = @import("zts-contracts").handler_contract;
const contract_builder_mod = @import("contract_builder.zig");
const function_specs_mod = @import("function_specs.zig");
const manifest_registry_mod = @import("manifest_registry.zig");
const bytecode_mod = @import("zts-engine").bytecode;
const source_diagnostics = @import("zts-base").source_diagnostics;
const source_frontend_mod = @import("zts-engine").source_frontend;
const string_mod = @import("zts-engine").string;
const effect_inference = @import("effect_inference.zig");
const intrinsic_lowering = @import("intrinsic_lowering.zig");

pub const validateSourceIntrinsics = intrinsic_lowering.validateSource;

const NodeIndex = ir_mod.NodeIndex;
const IrView = ir_mod.IrView;
const BoolChecker = bool_checker_mod.BoolChecker;
pub const SourceTypeFailure = source_diagnostics.SourceTypeFailure;
const TypeChecker = type_checker_mod.TypeChecker;
const StrictChecker = strict_checker_mod.StrictChecker;
const HandlerVerifier = handler_verifier_mod.HandlerVerifier;
const FlowChecker = flow_checker_mod.FlowChecker;
const AtomTable = context_mod.AtomTable;
const TypeEnv = type_env_mod.TypeEnv;
const TypePool = type_pool_mod.TypePool;
const TypeSyntax = parser_mod.type_syntax;
const HandlerContract = handler_contract_mod.HandlerContract;
const VerificationInfo = handler_contract_mod.VerificationInfo;
const ContractBuilder = contract_builder_mod.ContractBuilder;
const PatternDispatchTable = bytecode_mod.PatternDispatchTable;

/// Public because `buildModuleFacts` returns one and callers outside the
/// package need to name it. Reaching `zts.module_facts` directly for the same
/// type would widen the internal surface the boundary gate pins.
pub const ModuleFacts = module_facts_mod.ModuleFacts;
pub const EffectFacts = effect_inference.EffectFacts;
pub const EffectFactsRef = effect_inference.EffectFactsRef;
pub const ExportEffect = effect_inference.ExportEffect;
pub const ImportedEffect = effect_inference.ImportedEffect;
pub const ExportEffects = effect_inference.ExportEffects;

/// One completed module effect table, keyed by its stable graph identity.
pub const LoadedModuleEffects = struct {
    graph_index: modules_mod.module_graph.ModuleIndex,
    effects: ExportEffects,

    pub fn deinit(self: *LoadedModuleEffects, allocator: std.mem.Allocator) void {
        self.effects.deinit(allocator);
    }
};

/// Resolve file-import slots against completed modules from the same loaded graph.
/// The returned slice owns no names. The caller frees only the slice itself.
pub fn importedEffectsForLoadedModule(
    allocator: std.mem.Allocator,
    graph: *const modules_mod.ModuleGraph,
    module_index: modules_mod.module_graph.ModuleIndex,
    facts: *const ModuleFacts,
    available: []const LoadedModuleEffects,
) ![]ImportedEffect {
    var imported: std.ArrayList(ImportedEffect) = .empty;
    errdefer imported.deinit(allocator);

    const importing_path = graph.module_list.items[module_index].path;
    const importing_dir = modules_mod.file_resolver.dirName(importing_path);
    for (facts.imports.items) |record| {
        const resolved = modules_mod.resolver.resolve(record.module_specifier);
        const specifier = switch (resolved) {
            .file => |file| file,
            .virtual, .unknown => continue,
        };
        const path = try modules_mod.file_resolver.resolve(
            allocator,
            specifier,
            importing_dir,
            null,
        );
        const dependency_index = graph.modules.get(path);
        allocator.free(path);
        var effect: ExportEffect = .blocked;
        if (dependency_index) |wanted| {
            for (available) |*loaded| {
                if (loaded.graph_index != wanted) continue;
                effect = loaded.effects.lookup(record.imported_name);
                break;
            }
        }
        try imported.append(allocator, .{ .slot = record.slot, .effect = effect });
    }
    return imported.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Phase 1: Parsed
// ---------------------------------------------------------------------------

pub const ParsedModule = struct {
    pub const IntrinsicSource = struct {
        parser: *parser_mod.JsParser,
        module_path: []const u8,
    };

    ir_view: IrView,
    root: NodeIndex,
    atoms: ?*AtomTable,
    type_store: ?*const TypeSyntax.Store = null,
    /// Mutable owner retained by an admitted parser path. Intrinsic lowering
    /// must update this parser before any analyzer reads module facts.
    intrinsic_source: ?IntrinsicSource = null,
    /// The parser remains owned by the caller through the analysis session.
    scopes: ?*const @import("zts-engine").parser.ScopeAnalyzer = null,

    /// Adopt an already-parsed IR. Transitional: tighter gating belongs to WS5.
    pub fn fromExisting(ir_view: IrView, root: NodeIndex, atoms: ?*AtomTable) ParsedModule {
        return .{ .ir_view = ir_view, .root = root, .atoms = atoms };
    }

    pub fn fromTypedExisting(
        ir_view: IrView,
        root: NodeIndex,
        atoms: *AtomTable,
        type_store: *const TypeSyntax.Store,
    ) ParsedModule {
        return .{
            .ir_view = ir_view,
            .root = root,
            .atoms = atoms,
            .type_store = type_store,
        };
    }

    pub fn fromAdmittedParser(
        parser: *parser_mod.JsParser,
        root: NodeIndex,
        atoms: *AtomTable,
        module_path: []const u8,
    ) ParsedModule {
        return .{
            .ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants),
            .root = root,
            .atoms = atoms,
            .type_store = &parser.type_store,
            .intrinsic_source = .{
                .parser = parser,
                .module_path = module_path,
            },
        };
    }
};

/// Build the shared import index for a parsed module. Caller owns the result
/// and must keep it alive for as long as any analyzer that received it, exactly
/// like `ResolveOptions.type_env`.
///
/// A shared borrowed index cannot live inline inside `ResolvedModule` or
/// `CheckedModule`: both move by value, so other analyzers' pointers into them
/// would dangle. A checker's private fallback can live inline because it retains
/// no pointer to its own storage. Shared facts need stable caller storage, as
/// does the `ResolvedModule` that `CheckedModule` borrows.
pub fn buildModuleFacts(
    allocator: std.mem.Allocator,
    parsed: ParsedModule,
    registry: ?*const @import("manifest_registry.zig").Registry,
) !ModuleFacts {
    return ModuleFacts.build(allocator, parsed.ir_view, parsed.atoms, registry);
}

// ---------------------------------------------------------------------------
// Phase 2: Resolved (boolean + optional type checks)
// ---------------------------------------------------------------------------

pub const ResolveOptions = struct {
    /// When non-null, runs the TypeChecker as part of resolution. The pointed-to
    /// TypeEnv must outlive the returned ResolvedModule.
    type_env: ?*TypeEnv,
    /// Canonical import index built from this parsed module. Kept separate
    /// from module_facts, whose injected contract projections may be partial.
    /// The caller keeps this storage stable for the resolved checker's lifetime.
    type_import_facts: ?*const ModuleFacts = null,
    /// Default-on strict ZigTS profile (ZTS6xx). Type-directed rules run when
    /// type context exists; syntax/profile rules still run for untyped sources.
    strict: bool = true,
    /// Shared import index for this compile, built once by the caller. The
    /// pointed-to index must outlive the returned ResolvedModule. When null each
    /// analyzer builds a private one, which is what an un-migrated caller does.
    module_facts: ?*const ModuleFacts = null,
    /// Which sections the configured capability policy declares. Empty means no
    /// policy file, which is what a caller that has none passes.
    policy_sections: guard_catalog.SectionSet = .{},
    /// A dependency of a multi-module build is exempt from ZTS061 only.
    allow_raw_exported_boundary: bool = false,
    /// The signatures of the file imports of a module in a multi-module build.
    /// Null off the compile path of such a build, and the checker then types no
    /// file import. The pointed-to table must outlive the resolved module.
    file_import_signatures: ?*const import_signatures_mod.FileImportSignatures = null,
    /// Mandatory intrinsic refusals stop checks of the partially lowered tree.
    intrinsic_issues: []const intrinsic_lowering.ValidationIssue = &.{},
};

pub const ResolvedModule = struct {
    parsed: ParsedModule,
    bool_checker: BoolChecker,
    type_checker: ?TypeChecker,
    strict_checker: ?StrictChecker,
    bool_error_count: u32,
    strict_error_count: u32,

    pub fn deinit(self: *ResolvedModule) void {
        self.bool_checker.deinit();
        if (self.strict_checker) |*sc| sc.deinit();
        if (self.type_checker) |*tc| tc.deinit();
    }

    pub fn boolDiagnostics(self: *const ResolvedModule) []const bool_checker_mod.Diagnostic {
        return self.bool_checker.getDiagnostics();
    }

    pub fn typeDiagnostics(self: *const ResolvedModule) []const type_checker_mod.Diagnostic {
        if (self.type_checker) |*tc| return tc.getDiagnostics();
        return &.{};
    }

    pub fn strictDiagnostics(self: *const ResolvedModule) []const strict_checker_mod.Diagnostic {
        if (self.strict_checker) |*sc| return sc.getDiagnostics();
        return &.{};
    }

    pub fn typeErrorCount(self: *const ResolvedModule) u32 {
        var error_count: u32 = 0;
        for (self.typeDiagnostics()) |diagnostic| {
            if (diagnostic.severity == .err) error_count += 1;
        }
        return error_count;
    }

    /// Remove each boolean and strict diagnostic whose node is, or lies under, a
    /// node that already has a type error. The type error says what is wrong
    /// with that expression, and a second message about the same expression or
    /// about a part of it only repeats it. The check still fails on the type
    /// error, so no refusal is lost; the removed message returns once the type
    /// error is fixed, if it still applies. `resolve` keeps these diagnostics,
    /// because the containment tests above read them there: only a caller that
    /// reports to a person calls this.
    pub fn dropRepeatsOfTypeErrors(self: *ResolvedModule) void {
        const tc = if (self.type_checker) |*checker| checker else return;
        var has_error = false;
        for (tc.getDiagnostics()) |diagnostic| {
            if (diagnostic.severity == .err) has_error = true;
        }
        if (!has_error) return;

        const Covered = struct {
            view: IrView,
            type_diagnostics: []const type_checker_mod.Diagnostic,

            fn covers(self_: @This(), node: NodeIndex) bool {
                if (node == ir_mod.null_node) return false;
                for (self_.type_diagnostics) |diagnostic| {
                    if (diagnostic.severity != .err) continue;
                    if (self_.view.subtreeContains(diagnostic.node, node)) return true;
                }
                return false;
            }
        };
        const covered: Covered = .{
            .view = self.parsed.ir_view,
            .type_diagnostics = tc.getDiagnostics(),
        };
        self.bool_error_count = self.bool_checker.dropDiagnostics(covered, Covered.covers);
        if (self.strict_checker) |*sc| {
            self.strict_error_count = sc.dropDiagnostics(covered, Covered.covers);
        }
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    parsed: ParsedModule,
    opts: ResolveOptions,
) !ResolvedModule {
    if (opts.intrinsic_issues.len != 0 and opts.type_env == null) {
        return error.MissingIntrinsicTypeEnvironment;
    }
    var type_checker_opt: ?TypeChecker = null;
    if (opts.type_env) |env| {
        var tc = TypeChecker.init(
            allocator,
            parsed.ir_view,
            parsed.atoms,
            env,
        );
        errdefer tc.deinit();
        tc.import_facts = opts.type_import_facts;
        tc.scopes = parsed.scopes;
        tc.file_imports = opts.file_import_signatures;
        // The strict checker reports a match that is not exhaustive as ZTS603,
        // so the type checker leaves its ZTS205 out when strict runs.
        tc.strict_checker_follows = opts.strict;
        reportIntrinsicIssues(&tc, opts.intrinsic_issues);
        if (opts.intrinsic_issues.len == 0) _ = try tc.check(parsed.root);
        try tc.ensureHealthy();
        type_checker_opt = tc;
    }
    errdefer if (type_checker_opt) |*tc| tc.deinit();

    var bool_checker = BoolChecker.init(allocator, parsed.ir_view, parsed.atoms);
    bool_checker.facts.borrowed = opts.module_facts;
    bool_checker.authoritative_type_checker = if (type_checker_opt) |*tc| tc else null;
    bool_checker.refuse_untyped_operands = opts.strict;
    errdefer bool_checker.deinit();
    const bool_errors = if (opts.intrinsic_issues.len == 0)
        try bool_checker.check(parsed.root)
    else
        0;
    // The pointer targets stack-local optional storage. Consumers use the
    // stored diagnostics after this check.
    bool_checker.authoritative_type_checker = null;

    var strict_checker_opt: ?StrictChecker = null;
    var strict_errors: u32 = 0;
    if (opts.strict and opts.intrinsic_issues.len == 0) {
        const env_ptr: ?*const TypeEnv = if (type_checker_opt) |*tc| tc.env else null;
        const tc_ptr: ?*TypeChecker = if (type_checker_opt) |*tc| tc else null;
        var sc = StrictChecker.init(
            allocator,
            parsed.ir_view,
            parsed.atoms,
            env_ptr,
            tc_ptr,
        );
        sc.facts.borrowed = opts.module_facts;
        sc.policy_sections = opts.policy_sections;
        sc.allow_raw_exported_boundary = opts.allow_raw_exported_boundary;
        errdefer sc.deinit();
        strict_errors = try sc.check(parsed.root);
        if (type_checker_opt) |*tc| try tc.ensureHealthy();
        // The borrowed TypeEnv/TypeChecker pointers were stack-local; releasing
        // them via seal() before the ResolvedModule is moved out keeps any
        // stray future use a clean nullopt instead of UB.
        sc.seal();
        strict_checker_opt = sc;
    }

    return .{
        .parsed = parsed,
        .bool_checker = bool_checker,
        .type_checker = type_checker_opt,
        .strict_checker = strict_checker_opt,
        .bool_error_count = bool_errors,
        .strict_error_count = strict_errors,
    };
}

// ---------------------------------------------------------------------------
// Phase 3: Checked (handler verification + flow analysis)
// ---------------------------------------------------------------------------

const CheckedPassState = enum {
    ready,
    attempted,
    completed,
};

pub const CheckedModule = struct {
    resolved: *const ResolvedModule,
    verifier: HandlerVerifier,
    flow_checker: FlowChecker,
    verifier_error_count: u32,
    flow_error_count: u32,
    verifier_state: CheckedPassState,
    flow_state: CheckedPassState,

    pub fn init(
        allocator: std.mem.Allocator,
        resolved: *ResolvedModule,
        opts: CheckOptions,
    ) !CheckedModule {
        const tc_ptr: ?*TypeChecker = if (resolved.type_checker) |*tc| tc else null;
        const env_ptr: ?*const TypeEnv = if (resolved.type_checker) |*tc| tc.env else null;

        var verifier = HandlerVerifier.init(
            allocator,
            resolved.parsed.ir_view,
            resolved.parsed.atoms,
            env_ptr,
            tc_ptr,
        );
        verifier.facts.borrowed = opts.module_facts;
        errdefer verifier.deinit();

        var flow = FlowChecker.init(
            allocator,
            resolved.parsed.ir_view,
            resolved.parsed.atoms,
        );
        flow.scopes = resolved.parsed.scopes;
        flow.modules = opts.flow_modules;
        flow.initialization_order = opts.flow_initialization_order;
        flow.modules_complete = opts.flow_modules_complete;
        flow.env_public = opts.env_public;
        if (tc_ptr) |tc| flow.setTypeChecker(tc);
        errdefer flow.deinit();

        return .{
            .resolved = resolved,
            .verifier = verifier,
            .flow_checker = flow,
            .verifier_error_count = 0,
            .flow_error_count = 0,
            .verifier_state = .ready,
            .flow_state = .ready,
        };
    }

    pub fn deinit(self: *CheckedModule) void {
        self.flow_checker.deinit();
        self.verifier.deinit();
        // Caller owns `resolved`; don't deinit it here.
    }

    pub fn verifierDiagnostics(self: *const CheckedModule) []const handler_verifier_mod.Diagnostic {
        return self.verifier.getDiagnostics();
    }

    pub fn flowDiagnostics(self: *const CheckedModule) []const flow_checker_mod.Diagnostic {
        return self.flow_checker.getDiagnostics();
    }

    pub fn defendedPaths(self: *const CheckedModule) []const flow_checker_mod.DefendedPath {
        return self.flow_checker.getDefendedPaths();
    }

    pub fn verifierCompleted(self: *const CheckedModule) bool {
        return self.verifier_state == .completed;
    }

    pub fn flowCompleted(self: *const CheckedModule) bool {
        return self.flow_state == .completed;
    }

    pub fn runVerifier(self: *CheckedModule, handler_func: NodeIndex) !u32 {
        if (self.verifier_state != .ready) return error.PassAlreadyRun;
        self.verifier_state = .attempted;

        const error_count = try self.verifier.verify(handler_func);
        if (self.resolved.type_checker) |*tc| try tc.ensureHealthy();
        self.verifier_error_count = error_count;
        self.verifier_state = .completed;
        return error_count;
    }

    pub fn runModuleVerifier(self: *CheckedModule) !u32 {
        if (self.verifier_state != .ready) return error.PassAlreadyRun;
        self.verifier_state = .attempted;

        const error_count = try self.verifier.verifyModule();
        if (self.resolved.type_checker) |*tc| try tc.ensureHealthy();
        self.verifier_error_count = error_count;
        self.verifier_state = .completed;
        return error_count;
    }

    pub fn runFlow(self: *CheckedModule, handler_func: NodeIndex) !u32 {
        if (self.flow_state != .ready) return error.PassAlreadyRun;
        self.flow_state = .attempted;

        const error_count = try self.flow_checker.check(handler_func);
        if (self.resolved.type_checker) |*tc| try tc.ensureHealthy();
        self.flow_error_count = error_count;
        self.flow_state = .completed;
        return error_count;
    }
};

pub fn flowImportBindingKey(view: IrView, slot: u16) ?u32 {
    for (0..view.nodeCount()) |index| {
        const node: ir_mod.NodeIndex = @intCast(index);
        switch (view.getTag(node) orelse continue) {
            .import_specifier => {},
            // exhaustive: a node that is not an import specifier cannot bind the slot; no match returns null and the caller raises ImportNotFound.
            else => continue,
        }
        const specifier = view.getImportSpec(node) orelse continue;
        if (specifier.local_binding.slot == slot)
            return (@as(u32, specifier.local_binding.scope_id) << 16) | slot;
    }
    return null;
}

/// The node the flow evaluator copies for the export called `name`, or null.
///
/// A function export gives its function node. An `export const` with an
/// initializer gives the initializer: a `const` binding never changes, so one
/// copy made after the exporting module initializes is exact. A write through
/// the copy still reaches the exporting module, because the copy keeps its
/// origins. Null is a gap, and the caller marks the module graph incomplete.
/// An `export let` or `export var` gives null, because an import is a live
/// view and a copy would miss a later reassignment; admission refuses both
/// today. A re-export and an export list without a declaration give null too.
pub fn flowExportedBindingNode(view: IrView, atoms: *AtomTable, name: []const u8) ?ir_mod.NodeIndex {
    for (0..view.nodeCount()) |index| {
        const node: ir_mod.NodeIndex = @intCast(index);
        if ((view.getTag(node) orelse continue) != .export_decl) continue;
        const exported = view.getExportDecl(node) orelse continue;
        if (exported.declaration == ir_mod.null_node) continue;
        const tag = view.getTag(exported.declaration) orelse continue;
        if (tag != .function_decl and tag != .var_decl) continue;
        const declaration = view.getVarDecl(exported.declaration) orelse continue;
        const atom: @import("zts-engine").object.Atom = @fromBackingInt(@intCast(declaration.binding.name_atom));
        const declared_name = atom.toPredefinedName() orelse atoms.getName(atom) orelse continue;
        if (!std.mem.eql(u8, declared_name, name)) continue;
        const function_tag = view.getTag(declaration.init) orelse continue;
        if (function_tag == .function_expr or function_tag == .arrow_function) return declaration.init;
        if (tag == .var_decl and declaration.kind == .@"const" and declaration.init != ir_mod.null_node) return declaration.init;
    }
    return null;
}

/// The sink summary of a function imported from another file (plan unit F7).
// Borrowed source snapshots for the replacement flow evaluator. The I/O-owning
// tools retain these owners; the compiler never loads a file itself.
pub const FlowModuleView = @import("flow_interp.zig").ModuleView;
pub const FlowModuleId = @import("flow_interp.zig").ModuleId;
pub const FlowImportTarget = @import("flow_interp.zig").ImportTarget;
pub const FlowCaptureTable = @import("flow_interp.zig").CaptureTable;

/// Overlay completed flow facts without replacing unrelated contract facts.
pub fn projectFlowProperties(contract: *HandlerContract, flow: flow_checker_mod.FlowProperties) void {
    if (contract.properties) |*properties| {
        properties.no_secret_leakage = flow.no_secret_leakage;
        properties.no_credential_leakage = flow.no_credential_leakage;
        properties.input_validated = flow.input_validated;
        properties.pii_contained = flow.pii_contained;
        properties.injection_safe = flow.injection_safe;
        properties.deterministic = properties.deterministic and flow.deterministic;
        properties.idempotent = properties.deterministic and properties.retry_safe;
    }
}

/// Name the branch that cleared `deterministic` in the contract. The branch is the cause only
/// when the flow cleared the fact through a branch alone: `was_deterministic` says that the
/// contract held the fact before the flow ran, and `branch` is null when a varying value
/// reached the response. A value cause stays as the builder recorded it. The contract owns a
/// copy of the file of a dependency, and frees the one it replaces.
pub fn projectBranchCause(
    allocator: std.mem.Allocator,
    contract: *HandlerContract,
    was_deterministic: bool,
    branch: ?flow_checker_mod.BranchCause,
) !void {
    const properties = contract.properties orelse return;
    if (!was_deterministic or properties.deterministic) return;
    const found = branch orelse return;
    const file: ?[]const u8 = if (found.file) |path| try allocator.dupe(u8, path) else null;
    if (contract.owned_deterministic_branch_file) |old| allocator.free(old);
    contract.owned_deterministic_branch_file = file;
    contract.property_provenance.deterministic = .{
        .line = found.line,
        .column = found.column,
        .snippet = handler_contract_mod.deterministic_branch_snippet,
        .file = file,
    };
}

/// Name the cause of a failed `no_secret_leakage` in the contract: a sink that holds data of
/// unknown origin, or, when the evaluation was `cleared`, the code that the flow analysis could
/// not follow. A secret has its own diagnostic, so `origin` is null for it. The contract owns a
/// copy of the file of a dependency, and frees the one it replaces.
fn projectUnknownOrigin(
    allocator: std.mem.Allocator,
    contract: *HandlerContract,
    origin: ?flow_checker_mod.BranchCause,
    cleared: bool,
) !void {
    const properties = contract.properties orelse return;
    if (properties.no_secret_leakage) return;
    const found = origin orelse return;
    const file: ?[]const u8 = if (found.file) |path| try allocator.dupe(u8, path) else null;
    if (contract.owned_unknown_origin_file) |old| allocator.free(old);
    contract.owned_unknown_origin_file = file;
    contract.property_provenance.no_secret_leakage = .{
        .line = found.line,
        .column = found.column,
        .snippet = if (cleared) handler_contract_mod.unfollowed_code_snippet else handler_contract_mod.unknown_origin_snippet,
        .file = file,
    };
}

pub const CheckOptions = struct {
    /// Shared import index for this compile. Same lifetime rule as
    /// `ResolveOptions.module_facts`. An options struct rather than a fourth
    /// positional parameter so the next addition does not churn every call site.
    module_facts: ?*const ModuleFacts = null,
    /// Borrow the exact parser snapshots selected by the caller's traversal.
    flow_modules: []const FlowModuleView = &.{},
    flow_initialization_order: []const FlowModuleId = &.{},
    flow_modules_complete: bool = true,
    /// The policy's `env.public` names. Borrowed, and must outlive the session.
    /// Empty means every literal `env` name is secret (D-014).
    env_public: []const []const u8 = &.{},
};

// ---------------------------------------------------------------------------
// TypeEnvStorage - bundle of TypePool + TypeEnv with a stable address.
// `TypeEnv.init` captures `*TypePool`, so the pool must outlive the environment.
// The bundle must stay in final owner storage after initialization.
// ---------------------------------------------------------------------------

pub const TypeEnvStorage = struct {
    pool: TypePool = undefined,
    env: TypeEnv = undefined,
    initialized: bool = false,
    source_type_failure: ?SourceTypeFailure = null,

    pub fn initWithSource(
        self: *TypeEnvStorage,
        allocator: std.mem.Allocator,
        source: type_env_mod.SourceTypeInput,
    ) !void {
        try self.initWithImportsAndSource(allocator, null, source);
    }

    pub fn initWithImportsAndSource(
        self: *TypeEnvStorage,
        allocator: std.mem.Allocator,
        file_imports: ?*const import_signatures_mod.FileImportSignatures,
        source: type_env_mod.SourceTypeInput,
    ) !void {
        if (self.initialized) return error.TypeEnvironmentAlreadyInitialized;
        self.source_type_failure = null;
        self.pool = TypePool.init(allocator);
        errdefer self.pool.deinit(allocator);
        try self.pool.ensureHealthy();
        self.env = TypeEnv.init(allocator, &self.pool);
        errdefer self.env.deinit();
        try self.pool.ensureHealthy();
        module_types_mod.populateModuleTypes(&self.env, &self.pool, allocator);
        abi_types_mod.populateHandlerAbiTypes(&self.env, &self.pool, allocator);
        try self.pool.ensureHealthy();
        if (file_imports) |imports| try imports.installTypeImports(&self.env);
        self.env.populateSourceTypes(source) catch |err| {
            if (err != error.OutOfMemory) self.source_type_failure = self.env.sourceTypeFailure();
            return err;
        };
        try self.finishInitialization();
    }

    pub fn finishInitialization(self: *TypeEnvStorage) !void {
        try self.pool.ensureHealthy();
        self.initialized = true;
    }

    pub fn deinit(self: *TypeEnvStorage, allocator: std.mem.Allocator) void {
        if (!self.initialized) return;
        self.env.deinit();
        self.pool.deinit(allocator);
        self.initialized = false;
    }

    pub fn envPtr(self: *TypeEnvStorage) ?*TypeEnv {
        return if (self.initialized) &self.env else null;
    }

    pub fn sourceTypeFailure(self: *const TypeEnvStorage) ?SourceTypeFailure {
        return self.source_type_failure;
    }
};

fn reportIntrinsicIssues(
    checker: *TypeChecker,
    issues: []const intrinsic_lowering.ValidationIssue,
) void {
    for (issues) |issue| switch (issue) {
        .value_argument_count => |found| checker.reportIntrinsicValueArgumentCount(
            found.node,
            found.got,
        ),
        .type_argument_count => |found| checker.reportIntrinsicTypeArgumentCount(
            found.node,
            found.expected,
            found.got,
        ),
        .target_constraint => |found| checker.reportIntrinsicTargetConstraint(
            found.node,
            found.target,
        ),
        .base_mismatch => |found| checker.reportIntrinsicBaseMismatch(
            found.operand,
            found.nominal,
        ),
        .unsupported_reference => |found| checker.reportUnsupportedIntrinsicReference(
            found.node,
        ),
    };
}

pub const GraphFrontendValidation = struct {
    pub const FailureSink = struct {
        context: *anyopaque,
        report_type_diagnostics: *const fn (
            context: *anyopaque,
            module_path: []const u8,
            source: []const u8,
            view: IrView,
            checker: *const TypeChecker,
            type_store: *const parser_mod.type_syntax.Store,
            scopes: *const parser_mod.ScopeAnalyzer,
            atoms: *context_mod.AtomTable,
            facts: *const ModuleFacts,
        ) anyerror!void,
        report_unexported_type: *const fn (
            context: *anyopaque,
            module_path: []const u8,
            source: []const u8,
            specifier: []const u8,
            imported: []const u8,
            offset: u32,
        ) anyerror!void,
        report_source_type_failure: *const fn (
            context: *anyopaque,
            module_path: []const u8,
            source: []const u8,
            failure: SourceTypeFailure,
        ) anyerror!void,
    };

    allocator: std.mem.Allocator,
    atoms: *context_mod.AtomTable,
    check_types: bool,
    /// Runtime initialization needs boolean checks before any module executes.
    /// Build and CHECK perform these checks in their later analysis sessions.
    check_booleans: bool = false,
    /// Runtime initialization refuses a module with a strict (ZTS6xx) error.
    /// Build and CHECK run the strict checker in their own analysis pass.
    check_strict: bool = false,
    /// The policy sections that cover a computed capability argument. Read only
    /// with `check_strict`.
    policy_sections: guard_catalog.SectionSet = .{},
    exports: import_signatures_mod.ExportedSignatures,
    failure_sink: ?FailureSink = null,

    pub fn init(
        allocator: std.mem.Allocator,
        atoms: *context_mod.AtomTable,
        check_types: bool,
    ) GraphFrontendValidation {
        return .{
            .allocator = allocator,
            .atoms = atoms,
            .check_types = check_types,
            .exports = import_signatures_mod.ExportedSignatures.init(allocator),
        };
    }

    pub fn deinit(self: *GraphFrontendValidation) void {
        self.exports.deinit();
    }

    pub fn hook(self: *GraphFrontendValidation) modules_mod.compiler.FrontendValidation {
        return .{ .context = self, .validate = validate };
    }

    fn validate(
        raw_context: *anyopaque,
        graph: *const modules_mod.module_graph.ModuleGraph,
        graph_index: modules_mod.module_graph.ModuleIndex,
        parser: *parser_mod.JsParser,
        root: NodeIndex,
    ) anyerror!void {
        const self: *GraphFrontendValidation = @ptrCast(@alignCast(raw_context));
        if (@as(usize, graph_index) >= graph.module_list.items.len) return error.InvalidModuleIndex;
        const module = &graph.module_list.items[graph_index];
        const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
        var facts = try ModuleFacts.build(self.allocator, view, self.atoms, null);
        defer facts.deinit();
        var import_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer import_arena.deinit();
        const file_imports = try self.fileImportSignatures(
            import_arena.allocator(),
            graph,
            module.path,
            view,
            &parser.type_store,
        );
        var pool = type_pool_mod.TypePool.init(self.allocator);
        defer pool.deinit(self.allocator);
        var env = TypeEnv.init(self.allocator, &pool);
        defer env.deinit();
        module_types_mod.populateModuleTypes(&env, &pool, self.allocator);
        abi_types_mod.populateHandlerAbiTypes(&env, &pool, self.allocator);
        try file_imports.installTypeImports(&env);
        env.populateSourceTypes(.{ .direct = .{
            .store = &parser.type_store,
            .ir_view = view,
            .atoms = self.atoms,
            .module_path = module.path,
        } }) catch |err| {
            if (err != error.OutOfMemory) {
                if (env.sourceTypeFailure()) |failure| {
                    if (self.failure_sink) |sink| {
                        try sink.report_source_type_failure(
                            sink.context,
                            module.path,
                            module.source,
                            failure,
                        );
                    }
                    return error.TypeCheckFailed;
                }
            }
            return err;
        };
        var intrinsic_issues: intrinsic_lowering.ValidationIssues = .empty;
        defer intrinsic_issues.deinit(self.allocator);
        try intrinsic_lowering.validateAndLowerNominalConstructorsForAnalysis(
            self.allocator,
            parser,
            self.atoms,
            &env,
            &facts,
            &file_imports,
            &intrinsic_issues,
        );
        var checker = TypeChecker.init(
            self.allocator,
            IrView.fromIRStore(&parser.nodes, &parser.constants),
            self.atoms,
            &env,
        );
        checker.scopes = &parser.scopes;
        checker.file_imports = &file_imports;
        defer checker.deinit();
        checker.strict_checker_follows = self.check_strict;
        reportIntrinsicIssues(&checker, intrinsic_issues.items);
        const type_errors = if (intrinsic_issues.items.len == 0) try checker.check(root) else 0;
        try checker.ensureHealthy();
        if (intrinsic_issues.items.len > 0 or (self.check_types and type_errors != 0)) {
            if (self.failure_sink) |sink| {
                try sink.report_type_diagnostics(
                    sink.context,
                    module.path,
                    module.source,
                    IrView.fromIRStore(&parser.nodes, &parser.constants),
                    &checker,
                    &parser.type_store,
                    &parser.scopes,
                    self.atoms,
                    &facts,
                );
            }
            return error.TypeCheckFailed;
        }
        if (self.check_booleans) {
            var boolean_checker = BoolChecker.init(
                self.allocator,
                IrView.fromIRStore(&parser.nodes, &parser.constants),
                self.atoms,
            );
            defer boolean_checker.deinit();
            boolean_checker.facts.borrowed = &facts;
            boolean_checker.refuse_untyped_operands = self.check_strict;
            boolean_checker.authoritative_type_checker = if (self.check_types) &checker else null;
            if (try boolean_checker.check(root) != 0) return error.SoundModeViolation;
        }
        if (self.check_strict) {
            var strict_checker = StrictChecker.init(self.allocator, view, self.atoms, &env, &checker);
            defer strict_checker.deinit();
            strict_checker.facts.borrowed = &facts;
            strict_checker.policy_sections = self.policy_sections;
            // Only the entry module of the graph keeps ZTS061.
            strict_checker.allow_raw_exported_boundary = graph.runtimePosition(graph_index) != graph.execution_order.len - 1;
            if (try strict_checker.check(root) != 0) return error.SoundModeViolation;
            try checker.ensureHealthy();
        }
        try self.recordSourceTypeExports(module.path, &parser.type_store, &env);
        try checker.recordExportedSignatures(root, module.path, &self.exports);
    }

    fn fileImportSignatures(
        self: *GraphFrontendValidation,
        arena: std.mem.Allocator,
        graph: *const modules_mod.module_graph.ModuleGraph,
        importing_path: []const u8,
        view: IrView,
        store: *const TypeSyntax.Store,
    ) !import_signatures_mod.FileImportSignatures {
        var rows = std.ArrayList(import_signatures_mod.FileImportSignatures.Row).empty;
        const runtime_links = try graph.fileImportLinks(arena, importing_path, view, self.atoms);
        for (runtime_links) |link| {
            var row: import_signatures_mod.FileImportSignatures.Row = .{
                .specifier = link.specifier,
                .imported = link.imported,
                .sig = null,
            };
            if (link.target) |target| {
                const target_path = graph.module_list.items[target].path;
                if (self.exports.findValue(target_path, link.imported)) |exported| {
                    row.sig = exported.sig;
                    row.value_type = exported.value_type;
                }
            }
            try rows.append(arena, row);
        }
        for (store.type_only_modules.items) |type_module| {
            if (type_module.kind != .import_type) continue;
            const specifier = store.typeOnlySpecifier(type_module) orelse return error.InvalidTypeImport;
            const target = switch (modules_mod.resolve(specifier)) {
                .file => try graph.fileImportTarget(arena, importing_path, specifier) orelse
                    return error.UnresolvedTypeImport,
                .virtual => continue,
                .unknown => return error.UnresolvedTypeImport,
            };
            const target_path = graph.module_list.items[target].path;
            for (store.typeOnlyBindings(type_module)) |binding| {
                const imported = binding.imported_span.text(store.source);
                const local = binding.local_span.text(store.source);
                var row: import_signatures_mod.FileImportSignatures.Row = .{
                    .specifier = specifier,
                    .imported = imported,
                    .local = local,
                    .sig = null,
                };
                const exported = self.exports.findType(target_path, imported) orelse {
                    if (self.failure_sink) |sink| {
                        try sink.report_unexported_type(
                            sink.context,
                            importing_path,
                            store.source,
                            specifier,
                            imported,
                            binding.imported_span.start,
                        );
                    }
                    return error.UntypedTypeImport;
                };
                row.type_alias = exported.type_alias;
                row.brand_origin = exported.brand_origin;
                try rows.append(arena, row);
            }
        }
        return .{ .source = &self.exports.pool, .rows = try rows.toOwnedSlice(arena) };
    }

    fn recordSourceTypeExports(
        self: *GraphFrontendValidation,
        module_path: []const u8,
        store: *const TypeSyntax.Store,
        env: *TypeEnv,
    ) !void {
        for (store.declarations.items) |declaration| {
            if (declaration.export_span == null) continue;
            const name = declaration.name_span.text(store.source);
            var copier = self.exports.copierFrom(env.pool, env);
            defer copier.deinit();
            if (env.getGenericAlias(name)) |alias| {
                const copied = copier.copyGenericAlias(alias, name, name) orelse return error.UntypedTypeExport;
                try self.exports.addTypeAlias(module_path, name, .{ .generic = copied });
            } else if (env.getTypeAlias(name)) |type_idx| {
                const copied = copier.copyAlias(type_idx, name, name);
                if (copied == type_pool_mod.null_type_idx) return error.UntypedTypeExport;
                try self.exports.addTypeAlias(module_path, name, .{ .direct = copied });
            } else {
                return error.UntypedTypeExport;
            }
        }
        for (store.brand_declarations.items) |brand| {
            if (!brand.exported) continue;
            const name = brand.name_span.text(store.source);
            const origin = env.brandOrigin(name) orelse return error.UntypedTypeExport;
            if (!std.mem.eql(u8, origin.module_path, module_path)) return error.InvalidNominalOrigin;
            try self.exports.addBrand(module_path, name, origin.declaration_start);
        }
        try self.exports.pool.ensureHealthy();
    }
};

// ---------------------------------------------------------------------------
// One-shot contract extraction
// ---------------------------------------------------------------------------

/// Runs once per module during extraction, before the type check. An error stops the walk.
pub const ModuleScanFn = *const fn (IrView) anyerror!void;

pub const ExtractContractOptions = struct {
    strict: bool = true,
    dispatch: ?*const PatternDispatchTable = null,
    verification: ?VerificationInfo = null,
    source_types: ?ModuleSourceTypeInput = null,
    manifest_registry: ?*const manifest_registry_mod.Registry = null,
    module_scan: ?ModuleScanFn = null,
    read_file: ?modules_mod.module_graph.ReadFileFn = null,
    /// Shared import index for this compile. When set, `ContractBuilder` reads
    /// it instead of building an identical private one. Same lifetime rule as
    /// `ResolveOptions.module_facts`: it must outlive the returned contract's
    /// construction, not the contract itself, since the contract gets copies.
    module_facts: ?*const ModuleFacts = null,
    /// File-import effects prepared from earlier modules in one loaded graph.
    /// Borrowed through extraction only.
    imported_effects: []const ImportedEffect = &.{},
    /// Checked file-import types for an already validated graph module.
    file_import_signatures: ?*const import_signatures_mod.FileImportSignatures = null,
    /// Return an owned export table beside the contract.
    capture_export_effects: bool = false,
    /// Select the flow pass for `.sound_extraction`: `extractContract` runs it and applies
    /// the result to the contract.
    flow: bool = false,
};

pub const ModuleSourceTypeInput = union(type_env_mod.SourceTypeMode) {
    omitted,
    direct: []const u8,
};

fn normalizeModuleSourceTypes(explicit: ?ModuleSourceTypeInput) ModuleSourceTypeInput {
    return explicit orelse .omitted;
}

fn sourceTypeInput(
    parsed: ParsedModule,
    source: ModuleSourceTypeInput,
) !type_env_mod.SourceTypeInput {
    return switch (source) {
        .omitted => .omitted,
        .direct => |module_path| .{ .direct = .{
            .store = parsed.type_store orelse return error.DirectTypeSyntaxUnavailable,
            .ir_view = parsed.ir_view,
            .atoms = parsed.atoms orelse return error.DirectTypeSyntaxUnavailable,
            .module_path = module_path,
        } },
    };
}

fn consumerTypeSource(
    source: ModuleSourceTypeInput,
    env: *const TypeEnv,
) type_env_mod.ConsumerTypeSource {
    return switch (source) {
        .omitted => .omitted,
        .direct => .{ .direct = env },
    };
}

fn hasAuthoredSource(source: ModuleSourceTypeInput) bool {
    return switch (source) {
        .omitted => false,
        .direct => true,
    };
}

/// Owned outputs from one transactional contract extraction.
pub const ContractExtraction = struct {
    contract: HandlerContract,
    export_effects: ?ExportEffects = null,

    pub fn deinit(self: *ContractExtraction, allocator: std.mem.Allocator) void {
        self.contract.deinit(allocator);
        if (self.export_effects) |*effects| effects.deinit(allocator);
        self.export_effects = null;
    }
};

/// One write to state that outlives a request, as the flow pass found it.
pub const PersistentWrite = @import("flow_interp.zig").PersistentWrite;

/// The owned lists behind a `function_specs.StateWriters` view.
pub const StateWriterList = struct {
    flow_functions: std.ArrayList(NodeIndex) = .empty,
    flow_function_writes: std.ArrayList(?NodeIndex) = .empty,
    verifier_writes: std.ArrayList(NodeIndex) = .empty,

    pub fn deinit(self: *StateWriterList, allocator: std.mem.Allocator) void {
        self.flow_functions.deinit(allocator);
        self.flow_function_writes.deinit(allocator);
        self.verifier_writes.deinit(allocator);
    }

    pub fn view(self: *const StateWriterList) function_specs_mod.StateWriters {
        return .{
            .flow_functions = self.flow_functions.items,
            .flow_function_writes = self.flow_function_writes.items,
            .verifier_writes = self.verifier_writes.items,
        };
    }

    /// The writers of one flow module. A stack frame counts when its module is
    /// `module_id`, and a write node counts as a line of `ir_view` only when the
    /// write sits in `module_id`. `verifier_writes` are copied as given: the
    /// caller names the module-state writes that the verifier found in that
    /// module.
    pub fn forModule(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        module_id: FlowModuleId,
        persistent_writes: []const PersistentWrite,
        verifier_writes: []const NodeIndex,
    ) !StateWriterList {
        var list: StateWriterList = .{};
        errdefer list.deinit(allocator);
        for (persistent_writes) |write| {
            // A write in another module has no line in this module.
            const own_write: ?NodeIndex = if (write.module == module_id) write.node else null;
            for (write.stack) |entry| {
                if (entry.module != module_id) continue;
                if (std.mem.findScalar(NodeIndex, list.flow_functions.items, entry.node)) |index| {
                    list.flow_function_writes.items[index] = function_specs_mod.earlierWrite(
                        ir_view,
                        list.flow_function_writes.items[index],
                        own_write,
                    );
                    continue;
                }
                // A failure between the two appends leaves the write list
                // one short, which `StateWriters` reads as no write.
                try list.flow_functions.append(allocator, entry.node);
                try list.flow_function_writes.append(allocator, own_write);
            }
        }
        try list.verifier_writes.appendSlice(allocator, verifier_writes);
        return list;
    }
};

/// Owns the selected analysis passes for one parsed module.
/// Initialize this value in final caller storage before calling complete.
pub const ModuleAnalysisSession = struct {
    pub const Profile = enum {
        full,
        contract_only,
        sound_extraction,
    };

    pub const PassState = enum {
        skipped,
        ready,
        attempted,
        completed,
        refused,
    };

    const SessionState = enum {
        uninitialized,
        ready,
        analysis_attempted,
        completed,
    };

    const PathEffectState = union(enum) {
        unattempted,
        complete: EffectFacts,
        unavailable,
    };

    pub const FullOptions = struct {
        /// Borrowed through session completion and extraction.
        source_types: ?ModuleSourceTypeInput = null,
        strict: bool = true,
        manifest_registry: ?*const manifest_registry_mod.Registry = null,
        policy_sections: guard_catalog.SectionSet = .{},
        select_verifier: bool = false,
        select_flow: bool = false,
        /// Exempt the module from ZTS061 (`raw_exported_boundary_type`) alone.
        allow_raw_exported_boundary: bool = false,
        /// See `ResolveOptions.file_import_signatures`.
        file_import_signatures: ?*const import_signatures_mod.FileImportSignatures = null,
    };

    pub const ContractOnlyOptions = struct {
        extraction: ExtractContractOptions = .{},
    };

    pub const ContractContext = struct {
        dispatch: ?*const PatternDispatchTable = null,
        verification: ?VerificationInfo = null,
        /// Borrowed immutably through path fact preparation and extraction.
        imported_effects: []const ImportedEffect = &.{},
    };

    allocator: std.mem.Allocator = undefined,
    parsed: ParsedModule = undefined,
    profile: Profile = undefined,
    /// One option set for every profile. `.full` fills only `strict` and `manifest_registry`.
    extraction_opts: ExtractContractOptions = .{},
    allow_raw_exported_boundary: bool = false,
    file_import_signatures: ?*const import_signatures_mod.FileImportSignatures = null,
    policy_sections: guard_catalog.SectionSet = .{},
    /// `env.public` names for the standalone flow checker of a contract-only session.
    env_public: []const []const u8 = &.{},
    source_types: ModuleSourceTypeInput = .omitted,
    contract_context: ContractContext = .{},
    state: SessionState = .uninitialized,
    type_env_storage: TypeEnvStorage = .{},
    resolved: ?ResolvedModule = null,
    checked: ?CheckedModule = null,
    /// The checker the contract pass owns when `resolved` has none: the standalone session.
    contract_checker: ?TypeChecker = null,
    standalone_flow_checker: ?FlowChecker = null,
    resolution_facts: ?ModuleFacts = null,
    contract_facts: ?ModuleFacts = null,
    contract_effect_facts: ?EffectFacts = null,
    /// Verifier writes of this module for the export rows. Borrowed from the
    /// caller until extraction ends; see `setStateWriteNodes`.
    state_write_nodes: []const NodeIndex = &.{},
    data_exports: []const []const u8 = &.{},
    exported_effects: ?ExportEffects = null,
    path_effect_state: PathEffectState = .unattempted,
    resolution_state: PassState = .skipped,
    contract_type_state: PassState = .skipped,
    verifier_state: PassState = .skipped,
    flow_state: PassState = .skipped,
    flow_error_count: u32 = 0,
    extraction_state: PassState = .skipped,
    intrinsic_issues: intrinsic_lowering.ValidationIssues = .empty,

    pub fn initFull(
        self: *ModuleAnalysisSession,
        allocator: std.mem.Allocator,
        parsed: ParsedModule,
        opts: FullOptions,
    ) !void {
        if (self.state != .uninitialized) return error.AnalysisAlreadyInitialized;
        const source_types = normalizeModuleSourceTypes(opts.source_types);
        self.* = .{
            .allocator = allocator,
            .parsed = parsed,
            .profile = .full,
            .extraction_opts = .{
                .strict = opts.strict,
                .manifest_registry = opts.manifest_registry,
            },
            .policy_sections = opts.policy_sections,
            .source_types = source_types,
            .allow_raw_exported_boundary = opts.allow_raw_exported_boundary,
            .file_import_signatures = opts.file_import_signatures,
            .state = .ready,
            .resolution_state = .ready,
            .contract_type_state = .ready,
            .verifier_state = if (opts.select_verifier) .ready else .skipped,
            .flow_state = if (opts.select_flow) .ready else .skipped,
            .extraction_state = .ready,
        };
    }

    pub fn initContractOnly(
        self: *ModuleAnalysisSession,
        allocator: std.mem.Allocator,
        parsed: ParsedModule,
        opts: ContractOnlyOptions,
    ) !void {
        if (self.state != .uninitialized) return error.AnalysisAlreadyInitialized;
        self.* = .{
            .allocator = allocator,
            .parsed = parsed,
            .profile = .contract_only,
            .extraction_opts = opts.extraction,
            .source_types = .omitted,
            .contract_context = contextFromExtractOptions(opts.extraction),
            .state = .ready,
            .contract_type_state = .ready,
            .verifier_state = .skipped,
            .flow_state = .skipped,
            .extraction_state = .ready,
        };
    }

    pub fn initSoundExtraction(
        self: *ModuleAnalysisSession,
        allocator: std.mem.Allocator,
        parsed: ParsedModule,
        opts: ExtractContractOptions,
    ) !void {
        if (self.state != .uninitialized) return error.AnalysisAlreadyInitialized;
        const source_types = normalizeModuleSourceTypes(opts.source_types);
        self.* = .{
            .allocator = allocator,
            .parsed = parsed,
            .profile = .sound_extraction,
            .extraction_opts = opts,
            .source_types = source_types,
            .file_import_signatures = opts.file_import_signatures,
            .contract_context = contextFromExtractOptions(opts),
            .state = .ready,
            .resolution_state = .ready,
            .contract_type_state = .ready,
            .verifier_state = .skipped,
            .flow_state = if (opts.flow) .ready else .skipped,
            .extraction_state = .ready,
        };
    }

    pub fn deinit(self: *ModuleAnalysisSession) void {
        if (self.state == .uninitialized) return;

        self.clearProjection();
        self.intrinsic_issues.deinit(self.allocator);
        self.intrinsic_issues = .empty;
        if (self.standalone_flow_checker) |*flow| flow.deinit();
        self.standalone_flow_checker = null;
        if (self.contract_checker) |*checker| checker.deinit();
        self.contract_checker = null;
        if (self.resolved) |*resolved| resolved.deinit();
        self.resolved = null;
        self.type_env_storage.deinit(self.allocator);
        if (self.contract_facts) |*owned_contract| owned_contract.deinit();
        self.contract_facts = null;
        if (self.resolution_facts) |*owned_resolution| owned_resolution.deinit();
        self.resolution_facts = null;
        self.state = .uninitialized;
    }

    fn clearProjection(self: *ModuleAnalysisSession) void {
        if (self.path_effect_state == .complete) self.path_effect_state.complete.deinit(self.allocator);
        self.path_effect_state = .unattempted;
        if (self.exported_effects) |*effects| effects.deinit(self.allocator);
        self.exported_effects = null;
        if (self.checked) |*checked| checked.deinit();
        self.checked = null;
        if (self.contract_effect_facts) |*effects| effects.deinit(self.allocator);
        self.contract_effect_facts = null;
        self.contract_context = .{};
        self.state_write_nodes = &.{};
        self.flow_error_count = 0;
    }

    const DirectTypeState = struct {
        secondary_inference_count: usize,
        node_count: usize,
        member_count: usize,
        pool_failure: ?type_pool_mod.TypePoolError,
    };

    pub const DirectResolutionStamp = struct {
        next_atom_id: u32,
        types: DirectTypeState,
    };

    /// Record the state that compile can change after resolution.
    pub fn directResolutionStamp(self: *const ModuleAnalysisSession) ?DirectResolutionStamp {
        const resolved = if (self.resolved) |*value| value else return null;
        const checker = if (resolved.type_checker) |*value| value else return null;
        const atoms = self.parsed.atoms orelse return null;
        return .{
            .next_atom_id = atoms.next_id,
            .types = .{
                .secondary_inference_count = checker.secondary_inference_count,
                .node_count = checker.env.pool.nodes.items.len,
                .member_count = checker.env.pool.members.items.len,
                .pool_failure = checker.env.pool.failure,
            },
        };
    }

    /// Keep a successful direct compilation's resolution in place for CHECK.
    /// The caller has admitted the same source. CHECK prepares its own verifier,
    /// flow and contract passes because their inputs can differ from compile.
    pub fn prepareNextDirectCheck(
        self: *ModuleAnalysisSession,
        before_compile: DirectResolutionStamp,
        source: []const u8,
        path: []const u8,
        policy_sections: guard_catalog.SectionSet,
        env_public: []const []const u8,
    ) bool {
        if (self.profile != .full or self.state != .completed or self.resolution_state != .completed or
            self.extraction_state != .completed or self.contract_type_state != .completed or
            self.verifier_state != .completed or self.flow_state != .completed or
            self.extraction_opts.manifest_registry != null or self.file_import_signatures != null or
            !self.extraction_opts.strict or self.allow_raw_exported_boundary or
            !std.meta.eql(self.policy_sections, policy_sections))
        {
            return false;
        }
        const after_compile = self.directResolutionStamp() orelse return false;
        if (!std.meta.eql(before_compile.types, after_compile.types) or
            before_compile.next_atom_id > after_compile.next_atom_id)
        {
            return false;
        }
        const admitted = self.parsed.intrinsic_source orelse return false;
        if (self.source_types != .direct or !std.mem.eql(u8, self.source_types.direct, path) or
            !std.mem.eql(u8, admitted.module_path, path) or !std.mem.eql(u8, admitted.parser.source, source))
        {
            return false;
        }
        const checked = self.checkedModule() orelse return false;
        const previous_public = checked.flow_checker.env_public;
        if (previous_public.len != env_public.len) return false;
        for (previous_public, env_public) |previous, current| {
            if (!std.mem.eql(u8, previous, current)) return false;
        }

        self.clearProjection();
        // Compile only appends atoms. The serialized artifact already owns its names.
        const atoms = self.parsed.atoms orelse unreachable;
        atoms.discardAppended(before_compile.next_atom_id);
        self.verifier_state = .ready;
        self.flow_state = .ready;
        self.extraction_state = .ready;
        return true;
    }

    /// Release CHECK's projection while its flow views and policy are live.
    pub fn releaseDirectCheckProjection(self: *ModuleAnalysisSession) void {
        self.clearProjection();
        self.verifier_state = .skipped;
        self.flow_state = .skipped;
        self.extraction_state = .skipped;
    }

    pub fn complete(self: *ModuleAnalysisSession) !void {
        if (self.state != .ready) return error.AnalysisAlreadyAttempted;
        self.state = .analysis_attempted;

        try self.validateRequiredIntrinsics();

        switch (self.profile) {
            .full => try self.completeFull(),
            .contract_only => try self.completeContractOnly(),
            .sound_extraction => try self.completeSoundExtraction(),
        }
        self.state = .completed;
    }

    pub fn sourceTypeFailure(self: *const ModuleAnalysisSession) ?SourceTypeFailure {
        return self.type_env_storage.sourceTypeFailure();
    }

    pub fn facts(self: *ModuleAnalysisSession) !*const ModuleFacts {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        return self.completedContractFacts();
    }

    /// Prepare path effect facts once and freeze their imported dependencies.
    ///
    /// Effect analysis failure is conservative for path coverage. The path
    /// generator receives `.unavailable` and reports recursion instead of
    /// aborting path enumeration.
    pub fn pathEffectFacts(self: *ModuleAnalysisSession) !EffectFactsRef {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        switch (self.path_effect_state) {
            .complete => |*completed_effects| return .{ .complete = completed_effects },
            .unavailable => return .unavailable,
            .unattempted => {},
        }

        const owned_effects = effect_inference.buildEffectFacts(
            self.allocator,
            self.parsed.ir_view,
            self.parsed.atoms,
            self.parsed.root,
            // Sibling results keep a handler that calls a clean helper from a
            // relative import costed, and carry a sibling's recursion or escaped
            // function value into the handler. Without them every such import
            // is a blocked result, which is a lower bound.
            .{ .imported_effects = self.contract_context.imported_effects },
        ) catch {
            self.path_effect_state = .unavailable;
            return .unavailable;
        };
        self.path_effect_state = .{ .complete = owned_effects };
        return switch (self.path_effect_state) {
            .complete => |*published_effects| .{ .complete = published_effects },
            .unattempted, .unavailable => unreachable,
        };
    }

    pub fn resolvedForReport(self: *ModuleAnalysisSession) !*ResolvedModule {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        return if (self.resolved) |*resolved| resolved else error.AnalysisNotResolved;
    }

    pub fn refuseResolution(self: *ModuleAnalysisSession) void {
        if (self.resolution_state != .completed) return;
        self.resolution_state = .refused;
        if (self.verifier_state == .ready) self.verifier_state = .refused;
        if (self.flow_state == .ready) self.flow_state = .refused;
        if (self.extraction_state == .ready) self.extraction_state = .refused;
    }

    pub fn prepareChecked(
        self: *ModuleAnalysisSession,
        handler_func: ?NodeIndex,
        opts: CheckOptions,
    ) !void {
        if (self.profile != .full or self.resolution_state != .completed) {
            return error.AnalysisNotResolved;
        }
        if (self.verifier_state == .skipped and self.flow_state == .skipped) return;
        if (self.checked != null) return error.AnalysisPassAlreadyPrepared;
        if (handler_func == null) return;
        self.checked = try CheckedModule.init(
            self.allocator,
            try self.resolvedForReport(),
            opts,
        );
    }

    pub fn runVerifier(self: *ModuleAnalysisSession, handler_func: NodeIndex) !u32 {
        if (self.verifier_state != .ready) return error.AnalysisPassUnavailable;
        self.verifier_state = .attempted;
        const checked = if (self.checked) |*value| value else return error.AnalysisPassUnavailable;
        const count = try checked.runVerifier(handler_func);
        if (!checked.verifierCompleted()) return error.AnalysisPassIncomplete;
        self.verifier_state = .completed;
        return count;
    }

    /// Run the module checks on a module that has no handler function.
    /// `prepareChecked` creates no checked module without a handler, so this
    /// creates one. The flow pass stays unselected: a graph build runs flow
    /// over the whole graph in a later unit. The caller reads
    /// `has_module_mutation` and `unresolved_route_dispatch` from the verifier.
    pub fn runModuleVerifier(self: *ModuleAnalysisSession, opts: CheckOptions) !u32 {
        if (self.profile != .full or self.resolution_state != .completed) {
            return error.AnalysisNotResolved;
        }
        if (self.verifier_state != .ready) return error.AnalysisPassUnavailable;
        if (self.checked != null) return error.AnalysisPassAlreadyPrepared;
        self.checked = try CheckedModule.init(
            self.allocator,
            try self.resolvedForReport(),
            opts,
        );
        self.verifier_state = .attempted;
        const checked = &self.checked.?;
        const count = try checked.runModuleVerifier();
        if (!checked.verifierCompleted()) return error.AnalysisPassIncomplete;
        self.verifier_state = .completed;
        return count;
    }

    pub fn runFlow(self: *ModuleAnalysisSession, handler_func: NodeIndex) !u32 {
        if (self.flow_state != .ready) return error.AnalysisPassUnavailable;
        self.flow_state = .attempted;
        const count = if (self.checked) |*checked|
            try checked.runFlow(handler_func)
        else if (self.standalone_flow_checker) |*flow|
            try flow.check(handler_func)
        else
            return error.AnalysisPassUnavailable;
        if (self.checked) |*checked| {
            if (!checked.flowCompleted()) return error.AnalysisPassIncomplete;
        }
        self.flow_state = .completed;
        self.flow_error_count = count;
        return count;
    }

    pub fn checkedModule(self: *ModuleAnalysisSession) ?*CheckedModule {
        return if (self.checked) |*checked| checked else null;
    }

    pub fn completedFlow(self: *ModuleAnalysisSession) !*const FlowChecker {
        if (self.flow_state != .completed) return error.AnalysisPassIncomplete;
        if (self.checked) |*checked| {
            if (!checked.flowCompleted()) return error.AnalysisPassIncomplete;
            return &checked.flow_checker;
        }
        return if (self.standalone_flow_checker) |*flow| flow else error.AnalysisPassIncomplete;
    }

    pub fn setContractContext(
        self: *ModuleAnalysisSession,
        context: ContractContext,
    ) !void {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        try self.requireUnchangedPublishedEffects(context.imported_effects);
        self.contract_context = context;
    }

    pub fn setImportedEffects(
        self: *ModuleAnalysisSession,
        imported_effects: []const ImportedEffect,
    ) !void {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        try self.requireUnchangedPublishedEffects(imported_effects);
        self.contract_context.imported_effects = imported_effects;
    }

    /// Give the session the nodes of the module-state writes that the verifier
    /// named in this module. The export rows of a function that reaches one,
    /// and of a holder that holds one, then carry `writes_module_state`, so a
    /// module that imports them cannot prove `read_only` over them. Call it
    /// before contract extraction or `dischargeHelperCapsules`, which prepare
    /// the effect facts once. The slice is borrowed until extraction ends.
    pub fn setStateWriteNodes(
        self: *ModuleAnalysisSession,
        nodes: []const NodeIndex,
    ) !void {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        self.state_write_nodes = nodes;
    }

    /// Give the session the exports of this module whose checked type can hold
    /// no function. A module that reads such a constant then reads data. Call it
    /// before contract extraction. The slice is borrowed until extraction ends.
    pub fn setDataExports(self: *ModuleAnalysisSession, names: []const []const u8) !void {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        self.data_exports = names;
    }

    fn requireUnchangedPublishedEffects(
        self: *const ModuleAnalysisSession,
        imported_effects: []const ImportedEffect,
    ) !void {
        if (self.path_effect_state == .unattempted) return;
        // An unavailable attempt is cached too. Metadata may still change,
        // but contract extraction must see the same effect-producing inputs.
        const current = self.contract_context.imported_effects;
        if (current.len != imported_effects.len) return error.ImportedEffectsFrozen;
        for (current, imported_effects) |before, after| {
            if (before.slot != after.slot or
                std.meta.activeTag(before.effect) != std.meta.activeTag(after.effect))
                return error.ImportedEffectsFrozen;
            switch (before.effect) {
                .callable => |row| if (!row.eql(after.effect.callable)) return error.ImportedEffectsFrozen,
                .data => |row| if (!row.eql(after.effect.data)) return error.ImportedEffectsFrozen,
                .blocked => {},
            }
        }
    }

    pub fn extractContract(
        self: *ModuleAnalysisSession,
        filename: []const u8,
    ) !HandlerContract {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.resolution_state == .refused) return error.AnalysisNotResolved;
        if (self.verifier_state == .attempted or self.flow_state == .attempted) {
            return error.AnalysisPassIncomplete;
        }
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        self.extraction_state = .attempted;

        if (self.profile == .sound_extraction) {
            if (self.extraction_opts.module_scan) |scan| {
                try scan(self.parsed.ir_view);
                try self.finishSoundTypeSession();
            }
        }
        // The capsule discharge reads the writes that the flow pass found. A
        // module with type errors stops after extraction, as before.
        const type_errors = if (self.resolved) |*resolved| resolved.typeErrorCount() > 0 else false;
        if (!type_errors) try self.runSelectedFlow();
        var extraction = try self.extractDefaultResult(filename);
        errdefer extraction.deinit(self.allocator);

        if (self.resolved) |*resolved| {
            if (resolved.typeErrorCount() > 0) return error.SoundModeViolation;
        }
        try self.applyFlow(&extraction.contract);
        self.exported_effects = extraction.export_effects;
        extraction.export_effects = null;
        self.extraction_state = .completed;
        return extraction.contract;
    }

    /// The entry-module writes to persistent state that the finished passes
    /// found, for the capsule discharge. The flow pass names the functions
    /// that stood on the stack of a write. The verifier names the write nodes
    /// of module-state mutation, which covers a helper that no handler reaches.
    fn collectStateWriters(self: *ModuleAnalysisSession) !StateWriterList {
        const persistent: []const PersistentWrite = if (self.flow_state == .completed)
            (try self.completedFlow()).persistentWrites()
        else
            &.{};
        var verifier_writes: std.ArrayList(NodeIndex) = .empty;
        defer verifier_writes.deinit(self.allocator);
        if (self.checked) |*checked| {
            if (checked.verifierCompleted()) {
                for (checked.verifierDiagnostics()) |diagnostic| {
                    if (diagnostic.kind != .module_scope_mutation) continue;
                    try verifier_writes.append(self.allocator, diagnostic.node);
                }
            }
        }
        return StateWriterList.forModule(self.allocator, self.parsed.ir_view, 0, persistent, verifier_writes.items);
    }

    /// Discharge the `Proof<...>` and `Effects<...>` capsule of every helper of
    /// this module against `writers`, and return the capsule table. The module
    /// needs a completed full session with direct source types. Set the imported
    /// effects with `setImportedEffects` first. This builds no contract, so it
    /// makes no handler-level row, and it ends the session for contract
    /// extraction: the effect facts are prepared once.
    pub fn dischargeHelperCapsules(
        self: *ModuleAnalysisSession,
        writers: function_specs_mod.StateWriters,
    ) !function_specs_mod.CapsuleTable {
        if (self.state != .completed) return error.AnalysisNotCompleted;
        if (self.profile != .full or self.source_types != .direct) return error.AnalysisPassUnavailable;
        if (self.resolution_state != .completed) return error.AnalysisNotResolved;
        if (self.extraction_state != .ready) return error.ContractExtractionAlreadyAttempted;
        const checker = try self.completedTypeChecker();
        try checker.ensureHealthy();
        var opts = self.extraction_opts;
        opts.source_types = self.source_types;
        opts.module_facts = self.completedContractFacts();
        opts.imported_effects = self.contract_context.imported_effects;
        const effects = try self.prepareContractEffectFacts(opts, checker.env, null);
        self.extraction_state = .attempted;
        return function_specs_mod.dischargeWithStateWriters(
            self.allocator,
            effects,
            consumerTypeSource(self.source_types, checker.env),
            self.parsed.ir_view,
            writers,
        );
    }

    /// Run the selected flow pass when it has not run. A module with no handler
    /// function runs none.
    fn runSelectedFlow(self: *ModuleAnalysisSession) !void {
        switch (self.flow_state) {
            .skipped => return,
            .ready, .completed => {},
            .attempted, .refused => return error.AnalysisPassIncomplete,
        }
        const handler = handler_function_mod.findHandlerFunction(
            self.parsed.ir_view,
            self.parsed.root,
        ) orelse return;
        if (self.flow_state == .ready) _ = try self.runFlow(handler);
    }

    /// Apply the completed flow pass to the contract. A module with no handler
    /// function keeps the builder defaults.
    fn applyFlow(self: *ModuleAnalysisSession, contract: *HandlerContract) !void {
        switch (self.flow_state) {
            .skipped => return,
            .ready, .completed => {},
            .attempted, .refused => return error.AnalysisPassIncomplete,
        }
        _ = handler_function_mod.findHandlerFunction(
            self.parsed.ir_view,
            self.parsed.root,
        ) orelse return;
        const flow = try self.completedFlow();
        const was_deterministic = if (contract.properties) |held| held.deterministic else false;
        projectFlowProperties(contract, flow.getProperties());
        try projectBranchCause(self.allocator, contract, was_deterministic, flow.deterministicBranch());
        try projectUnknownOrigin(self.allocator, contract, flow.unknownOrigin(), flow.cleared());
    }

    /// Error count of the completed flow pass.
    pub fn flowErrorCount(self: *const ModuleAnalysisSession) u32 {
        return self.flow_error_count;
    }

    /// Transfer the export table after a successful extraction.
    pub fn takeExportEffects(self: *ModuleAnalysisSession) ?ExportEffects {
        if (self.extraction_state != .completed) return null;
        const result = self.exported_effects;
        self.exported_effects = null;
        return result;
    }

    fn completeFull(self: *ModuleAnalysisSession) !void {
        self.contract_facts = try buildModuleFacts(
            self.allocator,
            self.parsed,
            self.extraction_opts.manifest_registry,
        );
        if (hasAuthoredSource(self.source_types) and self.type_env_storage.envPtr() == null) {
            try self.type_env_storage.initWithImportsAndSource(
                self.allocator,
                self.file_import_signatures,
                try sourceTypeInput(self.parsed, self.source_types),
            );
        }
        self.resolved = try resolve(self.allocator, self.parsed, .{
            .type_env = self.type_env_storage.envPtr(),
            .strict = self.extraction_opts.strict,
            .module_facts = &self.contract_facts.?,
            .type_import_facts = &self.contract_facts.?,
            .policy_sections = self.policy_sections,
            .allow_raw_exported_boundary = self.allow_raw_exported_boundary,
            .file_import_signatures = self.file_import_signatures,
            .intrinsic_issues = self.intrinsic_issues.items,
        });
        if (self.resolved.?.type_checker) |*checker| try checker.ensureHealthy();
        self.resolution_state = .completed;
        if (self.resolved.?.type_checker != null) self.contract_type_state = .completed;
    }

    fn completeContractOnly(self: *ModuleAnalysisSession) !void {
        if (self.extraction_opts.module_scan != null) return error.IncompatibleAnalysisProfile;

        try self.completeStandaloneTypeSession();
        try self.prepareContractFacts();
        try self.prepareStandaloneFlow();
    }

    /// The flow checker of a profile with no `CheckedModule`. It sees no module views.
    fn prepareStandaloneFlow(self: *ModuleAnalysisSession) !void {
        if (self.flow_state != .ready) return;
        self.standalone_flow_checker = FlowChecker.init(
            self.allocator,
            self.parsed.ir_view,
            self.parsed.atoms,
        );
        self.standalone_flow_checker.?.scopes = self.parsed.scopes;
        self.standalone_flow_checker.?.env_public = self.env_public;
    }

    fn completeSoundExtraction(self: *ModuleAnalysisSession) !void {
        self.resolution_facts = try buildModuleFacts(self.allocator, self.parsed, null);
        const resolution_facts = &self.resolution_facts.?;

        if (hasAuthoredSource(self.source_types) and self.type_env_storage.envPtr() == null) {
            try self.type_env_storage.initWithImportsAndSource(
                self.allocator,
                self.file_import_signatures,
                try sourceTypeInput(self.parsed, self.source_types),
            );
        }
        self.resolved = try resolve(self.allocator, self.parsed, .{
            .type_env = self.type_env_storage.envPtr(),
            .strict = self.extraction_opts.strict,
            .module_facts = resolution_facts,
            .type_import_facts = resolution_facts,
            .file_import_signatures = self.file_import_signatures,
            .intrinsic_issues = self.intrinsic_issues.items,
        });
        self.resolution_state = .completed;
        const resolved = &self.resolved.?;
        if (resolved.bool_error_count > 0 or
            resolved.typeErrorCount() > 0 or
            resolved.strict_error_count > 0)
        {
            return error.SoundModeViolation;
        }

        try self.prepareStandaloneFlow();

        // A module scan runs in `extractContract`, before this tail.
        if (self.extraction_opts.module_scan != null) return;
        try self.finishSoundTypeSession();
    }

    fn validateRequiredIntrinsics(self: *ModuleAnalysisSession) !void {
        if (self.parsed.intrinsic_source) |source| {
            try parser_mod.markIntrinsicValidationRequirement(
                self.allocator,
                source.parser,
                self.parsed.atoms,
            );
        }
        const store = self.parsed.type_store orelse return;
        if (!store.requires_intrinsic_validation or store.intrinsics_validated) return;
        const source = self.parsed.intrinsic_source orelse return error.UnvalidatedIntrinsicSource;
        if (store != &source.parser.type_store) return error.InvalidIntrinsicSourceOwner;
        const atoms = self.parsed.atoms orelse return error.DirectTypeSyntaxUnavailable;

        if (hasAuthoredSource(self.source_types)) {
            try self.type_env_storage.initWithImportsAndSource(
                self.allocator,
                self.file_import_signatures,
                try sourceTypeInput(self.parsed, .{ .direct = source.module_path }),
            );
            try intrinsic_lowering.validateSourceForAnalysis(
                self.allocator,
                source.parser,
                atoms,
                self.type_env_storage.envPtr() orelse return error.AnalysisPassIncomplete,
                self.file_import_signatures,
                &self.intrinsic_issues,
            );
        } else {
            var validation_types: TypeEnvStorage = .{};
            defer validation_types.deinit(self.allocator);
            try validation_types.initWithImportsAndSource(
                self.allocator,
                self.file_import_signatures,
                try sourceTypeInput(self.parsed, .{ .direct = source.module_path }),
            );
            try intrinsic_lowering.validateSourceWithImports(
                self.allocator,
                source.parser,
                atoms,
                validation_types.envPtr() orelse return error.AnalysisPassIncomplete,
                self.file_import_signatures,
            );
        }

        self.parsed.ir_view = IrView.fromIRStore(
            &source.parser.nodes,
            &source.parser.constants,
        );
        self.parsed.type_store = &source.parser.type_store;
        self.parsed.scopes = &source.parser.scopes;
    }

    /// The type check and contract facts of a sound-extraction session.
    fn finishSoundTypeSession(self: *ModuleAnalysisSession) !void {
        if (self.resolved.?.type_checker) |*checker| {
            try checker.ensureHealthy();
            self.contract_type_state = .completed;
        } else {
            try self.completeStandaloneTypeSession();
        }
        try self.prepareContractFacts();
    }

    fn completeStandaloneTypeSession(self: *ModuleAnalysisSession) !void {
        if (self.contract_type_state != .ready) return error.AnalysisPassUnavailable;
        self.contract_type_state = .attempted;
        try self.type_env_storage.initWithSource(
            self.allocator,
            try sourceTypeInput(self.parsed, self.source_types),
        );
        self.contract_checker = TypeChecker.init(
            self.allocator,
            self.parsed.ir_view,
            self.parsed.atoms,
            self.type_env_storage.envPtr().?,
        );
        const checker = &self.contract_checker.?;
        checker.scopes = self.parsed.scopes;
        checker.import_facts = if (self.resolution_facts) |*facts_value|
            facts_value
        else if (self.contract_facts) |*facts_value|
            facts_value
        else
            null;
        reportIntrinsicIssues(checker, self.intrinsic_issues.items);
        if (self.intrinsic_issues.items.len == 0) _ = try checker.check(self.parsed.root);
        try checker.ensureHealthy();
        self.contract_type_state = .completed;
    }

    fn prepareContractFacts(self: *ModuleAnalysisSession) !void {
        if (self.extraction_opts.module_facts != null) return;
        // Without a registry the contract facts equal the resolution facts, so one copy serves both.
        if (self.profile == .sound_extraction and self.extraction_opts.manifest_registry == null) return;
        self.contract_facts = try buildModuleFacts(
            self.allocator,
            self.parsed,
            self.extraction_opts.manifest_registry,
        );
    }

    fn completedContractFacts(self: *ModuleAnalysisSession) *const ModuleFacts {
        if (self.profile != .full) {
            if (self.extraction_opts.module_facts) |injected| return injected;
        }
        if (self.contract_facts) |*owned_contract| return owned_contract;
        // Graph import mapping precedes the module scan.
        if (self.resolution_facts) |*owned_resolution| return owned_resolution;
        unreachable;
    }

    fn completedTypeChecker(self: *ModuleAnalysisSession) !*TypeChecker {
        if (self.contract_type_state == .ready) {
            try self.completeStandaloneTypeSession();
        }
        if (self.contract_type_state != .completed) return error.AnalysisPassIncomplete;
        if (self.resolved) |*resolved| {
            if (resolved.type_checker) |*checker| return checker;
        }
        return if (self.contract_checker) |*checker| checker else error.AnalysisPassIncomplete;
    }

    fn prepareContractEffectFacts(
        self: *ModuleAnalysisSession,
        opts: ExtractContractOptions,
        type_env: *const TypeEnv,
        handler_fn: ?NodeIndex,
    ) !*const EffectFacts {
        if (self.contract_effect_facts != null) return error.ContractEffectFactsAlreadyPrepared;
        const built = try effect_inference.buildEffectFacts(
            self.allocator,
            self.parsed.ir_view,
            self.parsed.atoms,
            self.parsed.root,
            .{
                .manifest_registry = opts.manifest_registry,
                .module_facts = self.completedContractFacts(),
                .type_source = consumerTypeSource(self.source_types, type_env),
                .imported_effects = opts.imported_effects,
                .state_write_nodes = self.state_write_nodes,
                .data_exports = self.data_exports,
                .contract_projection = .{ .complete = .{ .selected_handler = handler_fn } },
            },
        );
        self.contract_effect_facts = built;
        return &self.contract_effect_facts.?;
    }

    fn extractDefaultResult(
        self: *ModuleAnalysisSession,
        filename: []const u8,
    ) !ContractExtraction {
        const checker = try self.completedTypeChecker();
        try checker.ensureHealthy();
        return self.extractCheckedResult(filename, self.extraction_opts, checker);
    }

    fn extractCheckedResult(
        self: *ModuleAnalysisSession,
        filename: []const u8,
        base_opts: ExtractContractOptions,
        checker: *TypeChecker,
    ) !ContractExtraction {
        var opts = base_opts;
        opts.source_types = if (self.profile == .contract_only) .omitted else self.source_types;
        opts.module_facts = self.completedContractFacts();
        opts.dispatch = self.contract_context.dispatch;
        opts.verification = self.contract_context.verification;
        opts.imported_effects = self.contract_context.imported_effects;
        const handler_fn = handler_function_mod.findHandlerFunction(
            self.parsed.ir_view,
            self.parsed.root,
        );
        const handler_loc = if (handler_fn) |handler| self.parsed.ir_view.getLoc(handler) else null;
        const effects = try self.prepareContractEffectFacts(opts, checker.env, handler_fn);
        var writers = try self.collectStateWriters();
        defer writers.deinit(self.allocator);
        var extraction = try buildContractResultOn(
            self.allocator,
            self.parsed,
            filename,
            opts,
            checker.env,
            checker,
            consumerTypeSource(self.source_types, checker.env),
            handler_fn,
            handler_loc,
            self.completedContractFacts(),
            effects,
            writers.view(),
        );
        errdefer extraction.deinit(self.allocator);
        try checker.ensureHealthy();
        return extraction;
    }

    fn contextFromExtractOptions(opts: ExtractContractOptions) ContractContext {
        return .{
            .dispatch = opts.dispatch,
            .verification = opts.verification,
            .imported_effects = opts.imported_effects,
        };
    }
};

/// Build a contract from completed immutable module and effect facts.
fn buildContractResultOn(
    allocator: std.mem.Allocator,
    parsed: ParsedModule,
    filename: []const u8,
    opts: ExtractContractOptions,
    type_env: *const TypeEnv,
    type_checker: *TypeChecker,
    source_types: type_env_mod.ConsumerTypeSource,
    handler_fn: ?NodeIndex,
    handler_loc: ?ir_mod.SourceLocation,
    module_facts: *const ModuleFacts,
    effect_facts: *const EffectFacts,
    state_writers: function_specs_mod.StateWriters,
) !ContractExtraction {
    var builder = ContractBuilder.initForBuildWithTypeSource(
        allocator,
        parsed.ir_view,
        parsed.atoms,
        type_env,
        type_checker,
        source_types,
        module_facts,
        effect_facts,
    );
    builder.manifest_registry = opts.manifest_registry;
    builder.capture_export_effects = opts.capture_export_effects;
    builder.strict_passed = opts.strict;
    builder.state_writers = state_writers;
    defer builder.deinit();

    var contract = try builder.build(
        filename,
        handler_loc,
        handler_fn,
        parsed.root,
        opts.dispatch,
        opts.verification,
    );
    errdefer contract.deinit(allocator);
    return .{
        .contract = contract,
        .export_effects = builder.takeExportEffects(),
    };
}

/// Parse and resolve the original source, then return
/// an owned handler contract. The caller must deinit the returned contract.
pub fn extractContract(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    opts: ExtractContractOptions,
) !HandlerContract {
    var frontend: source_frontend_mod.DirectCheckSource = undefined;
    try frontend.initCompileInPlace(allocator, allocator, source, filename);
    defer frontend.deinit();
    const root = switch (frontend.parse_outcome) {
        .accepted => |accepted| accepted,
        .parser_refused => |refusal| return refusal.first_error,
        .terminal_admission_refused => |failure| return source_frontend_mod.prepareErrorForAdmissionFailure(failure),
        .recovered_admission_refused => unreachable,
    };
    const ir_view = IrView.fromIRStore(&frontend.parser.nodes, &frontend.parser.constants);
    try frontend.parser.type_store.validateRuntimeOwners(allocator, ir_view);
    var parsed = ParsedModule.fromAdmittedParser(&frontend.parser, root, &frontend.atoms, filename);
    parsed.scopes = &frontend.parser.scopes;
    var contract_opts = opts;
    contract_opts.source_types = opts.source_types orelse .{ .direct = filename };
    if (hasFileImports(ir_view, &frontend.parser.type_store)) {
        const read_file = opts.read_file orelse return error.FileImportReaderRequired;
        return extractMultiModuleContractWithEntry(allocator, source, filename, read_file, &frontend.atoms, contract_opts);
    }

    var single_module_opts = contract_opts;
    single_module_opts.flow = true;
    var analysis: ModuleAnalysisSession = .{};
    try analysis.initSoundExtraction(allocator, parsed, single_module_opts);
    defer analysis.deinit();
    try analysis.complete();
    var contract = try analysis.extractContract(filename);
    errdefer contract.deinit(allocator);
    return contract;
}

pub fn hasFileImports(ir_view: IrView, type_store: ?*const TypeSyntax.Store) bool {
    for (0..ir_view.nodeCount()) |idx| {
        const tag = ir_view.getTag(@intCast(idx)) orelse continue;
        if (tag != .import_decl) continue;

        const import_decl = ir_view.getImportDecl(@intCast(idx)) orelse continue;
        const module_name = ir_view.getString(import_decl.module_idx) orelse continue;
        switch (modules_mod.resolver.resolve(module_name)) {
            .file => return true,
            .virtual, .unknown => {},
        }
    }

    const store = type_store orelse return false;
    for (store.type_only_modules.items) |type_module| {
        if (type_module.kind != .import_type) continue;
        const module_name = store.typeOnlySpecifier(type_module) orelse continue;
        switch (modules_mod.resolver.resolve(module_name)) {
            .file => return true,
            .virtual, .unknown => {},
        }
    }
    return false;
}

fn extractMultiModuleContractWithEntry(
    allocator: std.mem.Allocator,
    entry_source: []const u8,
    entry_filename: []const u8,
    read_file: modules_mod.module_graph.ReadFileFn,
    atoms: *AtomTable,
    opts: ExtractContractOptions,
) !HandlerContract {
    var graph = modules_mod.ModuleGraph.init(allocator);
    defer graph.deinit();
    try graph.build(entry_filename, entry_source, read_file);
    graph.checkBindings() catch |err| {
        var message_buffer: [1024]u8 = undefined;
        if (!@import("builtin").is_test) std.debug.print("{s}\n", .{graph.bindingRefusalMessage(&message_buffer)});
        return err;
    };

    var strings = string_mod.StringTable.init(allocator);
    defer strings.deinit();

    var frontend_validation = GraphFrontendValidation.init(allocator, atoms, false);
    defer frontend_validation.deinit();
    var module_compiler = modules_mod.ModuleCompiler.init(allocator, atoms, &strings);
    module_compiler.frontend_validation = frontend_validation.hook();
    var compile_result = try module_compiler.compileAll(&graph);
    defer compile_result.deinit();
    defer {
        for (compile_result.codegens) |*codegen| codegen.freeOwnedConstantPayloads();
    }

    var merged = try handler_contract_mod.initMergedContract(allocator, entry_filename);
    errdefer merged.deinit(allocator);

    var loaded_effects: std.ArrayList(LoadedModuleEffects) = .empty;
    defer {
        for (loaded_effects.items) |*loaded| loaded.deinit(allocator);
        loaded_effects.deinit(allocator);
    }

    const entry_index = graph.execution_order.len - 1;
    for (graph.execution_order, 0..) |graph_idx, idx| {
        const compile_position = compile_result.positionOfModule(graph_idx) orelse
            return error.AnalysisPassIncomplete;
        const compiled_module = compile_result.modules[compile_position];
        const js_parser = &compile_result.parsers[compile_position];
        const module = &graph.module_list.items[graph_idx];
        const is_entry = idx == entry_index;
        const module_view = IrView.fromIRStore(&js_parser.nodes, &js_parser.constants);
        var parsed = ParsedModule.fromTypedExisting(module_view, compiled_module.root, atoms, &js_parser.type_store);
        parsed.scopes = &js_parser.scopes;

        var link_arena = std.heap.ArenaAllocator.init(allocator);
        defer link_arena.deinit();
        const file_imports = try frontend_validation.fileImportSignatures(
            link_arena.allocator(),
            &graph,
            module.path,
            module_view,
            &js_parser.type_store,
        );

        var module_opts = opts;
        if (is_entry) {
            module_opts.source_types = switch (opts.source_types orelse .omitted) {
                .omitted => .omitted,
                .direct => .{ .direct = module.path },
            };
        } else {
            module_opts.source_types = .omitted;
        }
        module_opts.read_file = null;
        module_opts.capture_export_effects = true;
        module_opts.flow = false;
        module_opts.file_import_signatures = &file_imports;
        if (!is_entry) {
            module_opts.dispatch = null;
            module_opts.verification = null;
        }

        var analysis: ModuleAnalysisSession = .{};
        try analysis.initSoundExtraction(allocator, parsed, module_opts);
        defer analysis.deinit();
        try analysis.complete();

        const imported_effects = try importedEffectsForLoadedModule(
            allocator,
            &graph,
            graph_idx,
            try analysis.facts(),
            loaded_effects.items,
        );
        defer allocator.free(imported_effects);
        try analysis.setImportedEffects(imported_effects);

        var module_contract = try analysis.extractContract(module.path);
        defer module_contract.deinit(allocator);
        try handler_contract_mod.mergeModuleContract(allocator, &merged, &module_contract, is_entry);

        var export_effects = analysis.takeExportEffects() orelse
            return error.ExportEffectsNotCaptured;
        loaded_effects.append(allocator, .{
            .graph_index = graph_idx,
            .effects = export_effects,
        }) catch |err| {
            export_effects.deinit(allocator);
            return err;
        };
    }

    return merged;
}

fn compileGraphTypeTransportFixture(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    entry_source: []const u8,
) !void {
    const file_io = @import("zts-engine").file_io;
    const entry_path = try std.fs.path.join(allocator, &.{ root_path, "entry.ts" });
    defer allocator.free(entry_path);
    var graph = modules_mod.ModuleGraph.init(allocator);
    defer graph.deinit();
    try graph.build(entry_path, entry_source, file_io.readFileForModuleGraph);
    var atoms = AtomTable.init(allocator);
    defer atoms.deinit();
    var strings = string_mod.StringTable.init(allocator);
    defer strings.deinit();
    var validation = GraphFrontendValidation.init(allocator, &atoms, true);
    defer validation.deinit();
    var compiler = modules_mod.ModuleCompiler.init(allocator, &atoms, &strings);
    compiler.frontend_validation = validation.hook();
    var compiled = try compiler.compileAll(&graph);
    defer compiled.deinit();
    defer for (compiled.codegens) |*codegen| codegen.freeOwnedConstantPayloads();
}

test "graph frontend transports renamed brands aliases and recursive generics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "types.ts",
        .data =
        \\import type { Nominal as N } from "zttp:core";
        \\export declare const wireBrand: unique symbol;
        \\export type Wire = N<string, typeof wireBrand>;
        \\export type Box<T> = { value: T };
        \\export type Chain<T> = { value: T; next: Chain<T> | null };
        \\export function wireValue(): string { return "ok"; }
        ,
    });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try compileGraphTypeTransportFixture(
        allocator,
        root_path,
        \\import type { wireBrand as localBrand, Wire as Message, Box as Package, Chain as List } from "./types.ts";
        \\import type { Nominal as N } from "zttp:core";
        \\import { nominal as make } from "zttp:core";
        \\import { wireValue } from "./types.ts";
        \\type Local = N<string, typeof localBrand>;
        \\const message: Message = make<Message>(wireValue());
        \\const local: Local = make<Local>("ok");
        \\const box: Package<string> = { value: String(message) };
        \\const tail: List<string> = { value: String(local), next: null };
        \\const head: List<string> = { value: box.value, next: null };
        \\export const result = [head.value, tail.value].join("");
        ,
    );
}

test "graph frontend keeps one brand compatible across imported aliases" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "types.ts",
        .data =
        \\import type { Nominal as N } from "zttp:core";
        \\export declare const sharedBrand: unique symbol;
        \\export type Left = N<string, typeof sharedBrand>;
        \\export type Right = N<string, typeof sharedBrand>;
        ,
    });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try compileGraphTypeTransportFixture(
        allocator,
        root_path,
        \\import type { Left as A, Right as B } from "./types.ts";
        \\import { nominal as make } from "zttp:core";
        \\const left: A = make<A>("same");
        \\const right: B = left;
        \\export const result = String(right);
        ,
    );
}

test "graph frontend keeps equal brand names from different files incompatible" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const branded_source =
        \\import type { Nominal as N } from "zttp:core";
        \\export declare const sharedBrand: unique symbol;
        \\export type Id = N<string, typeof sharedBrand>;
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "left.ts", .data = branded_source });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "right.ts", .data = branded_source });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try std.testing.expectError(
        error.TypeCheckFailed,
        compileGraphTypeTransportFixture(
            allocator,
            root_path,
            \\import type { Id as Left } from "./left.ts";
            \\import type { Id as Right } from "./right.ts";
            \\import { nominal as make } from "zttp:core";
            \\const left: Left = make<Left>("different");
            \\const right: Right = left;
            \\export const result = String(right);
            ,
        ),
    );
}

test "graph frontend refuses an unexported type import" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "types.ts",
        .data = "type Hidden = string;\nexport type Public = string;\n",
    });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try std.testing.expectError(
        error.UntypedTypeImport,
        compileGraphTypeTransportFixture(
            allocator,
            root_path,
            "import type { Hidden } from \"./types.ts\";\nconst value: Hidden = \"x\";\n",
        ),
    );
}

test "graph frontend refuses a value imported as a type" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "values.ts",
        .data = "export const Value = \"x\";\n",
    });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try std.testing.expectError(
        error.UntypedTypeImport,
        compileGraphTypeTransportFixture(
            allocator,
            root_path,
            "import type { Value } from \"./values.ts\";\nconst value: Value = \"x\";\n",
        ),
    );
}

test "graph frontend checks imported nominal constructor operands" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "id.ts",
        .data =
        \\import type { Nominal as N } from "zttp:core";
        \\export declare const idBrand: unique symbol;
        \\export type Id = N<string, typeof idBrand>;
        \\export function numberValue(): number { return 1; }
        ,
    });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try std.testing.expectError(
        error.TypeCheckFailed,
        compileGraphTypeTransportFixture(
            allocator,
            root_path,
            \\import type { Id } from "./id.ts";
            \\import { numberValue } from "./id.ts";
            \\import { nominal as make } from "zttp:core";
            \\const id: Id = make<Id>(numberValue());
            ,
        ),
    );
}

test "graph frontend refuses an unknown type module" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root_path = root_buffer[0..root_length];
    try std.testing.expectError(
        error.ParseError,
        compileGraphTypeTransportFixture(
            allocator,
            root_path,
            "import type { Missing } from \"unknown:types\";\nconst value: Missing = \"x\";\n",
        ),
    );
}
