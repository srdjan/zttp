//! zts - Zig TypeScript compiler
//!
//! A performance-oriented JavaScript engine featuring:
//! - Generational GC with bump allocation
//! - SIMD-accelerated string operations
//! - Hidden classes and inline caching
//! - Lock-free runtime pooling
//!
//! ## Quick Start
//!
//! ```zig
//! const zts = @import("zts");
//!
//! // Create a runtime pool
//! var pool = try zts.LockFreePool.init(allocator, .{});
//! defer pool.deinit();
//!
//! // Acquire a runtime
//! const runtime = try pool.acquire();
//! defer pool.release(runtime);
//!
//! // Execute JavaScript
//! const result = runtime.ctx.eval("1 + 2");
//! ```
//!
//! ## Stability of this surface
//!
//! Two tiers are re-exported below:
//!
//! - **Stable public surface** - the convenience type and entry-point
//!   re-exports near the bottom of this file (`JSValue`, `Context`, `GC`,
//!   `LockFreePool`, `Runtime`, `Interpreter`, `Parser`, `strip`,
//!   `createContext`, ...). These are the curated surface for embedding the
//!   engine and are kept deliberately small and stable.
//! - **Internal implementation modules** - the `pub const <module> =
//!   @import("...")` re-exports in the next section. They are exposed only so
//!   the in-repo runtime, tools, and pi packages can share implementation; they
//!   are NOT a curated public API and may change between releases without
//!   notice. Depend on them only from within this repository, and prefer the
//!   curated types above for anything new.
//!
//! The second tier is gated, not merely documented.
//! `scripts/module-boundary.allow` records which internal module each consumer
//! package may name, and `zts-graph-gate module-boundary` (the
//! `test-module-boundary` build step, which `zig build test` depends on) fails
//! both on an unlisted reach and on a listed row nothing uses any more. That
//! is an allowlist, not a compiler-enforced split: every consumer still
//! imports one `zts` module and they all move together under one test suite.

// The four tiers this umbrella re-exports. Each is a separate build module,
// declared in packages/zts/build.zig and layered lowest-first:
//
//   zts-base <- zts-contracts <- zts-engine <- zts-compiler
//
// This file names all four and nothing names this file, so the umbrella adds
// no edge to that graph. A tier reaching another tier by relative path would
// compile a second copy of the file into itself;
// `zig build test-zts-layering` fails on that, and so does zig.
const base = @import("zts-base");
const contracts = @import("zts-contracts");
const engine = @import("zts-engine");
const compiler = @import("zts-compiler");

const std = @import("std");
const diagnostic_projection = compiler.diagnostic_projection;
// The contract extraction pass. Named here rather than through
// `handler_contract.zig`, which holds the contract's data and serialization and
// must not drag the extractor's dependencies along behind an alias.
const contract_builder = compiler.contract_builder;

// ============================================================================
// Internal implementation modules (no cross-release stability guarantee).
// Exposed for the in-repo runtime/tools/pi packages; prefer the curated public
// types in the "Stable public surface" section below. See the Stability note
// at the top of this file.
// ============================================================================
pub const value = engine.value;
pub const heap = engine.heap;
pub const gc = engine.gc;
pub const string = engine.string;
pub const object = engine.object;
pub const context = engine.context;
pub const bytecode = engine.bytecode;
pub const interpreter = engine.interpreter;

pub const builtins = engine.builtins;
// New two-pass parser with proper function compilation
pub const parser = engine.parser;
pub const pool = engine.pool;
pub const http = engine.http;
pub const bytes = engine.bytes;
pub const printer = engine.printer;
pub const bytecode_cache = engine.bytecode_cache;
pub const bytecode_opt = engine.bytecode_opt;
pub const arena = engine.arena;
pub const handler_analyzer = engine.handler_analyzer;
pub const handler_verifier = compiler.handler_verifier;
pub const handler_contract = contracts.handler_contract;
pub const handler_policy = engine.handler_policy;
pub const policy = engine.policy;
pub const bool_checker = compiler.bool_checker;
pub const flow_checker = compiler.flow_checker;
pub const path_generator = compiler.path_generator;
pub const counterexample = compiler.counterexample;
pub const proof_trace = compiler.proof_trace;
pub const repair_plan = compiler.repair_plan;
pub const json_utils = base.json_utils;
pub const fault_coverage = compiler.fault_coverage;
pub const property_diagnostics = compiler.property_diagnostics;
/// The canonical egress endpoint rule and the resolved-address scopes.
pub const endpoint = base.endpoint;

/// The canonical guard identifier rule.
pub const identifier = base.identifier;

/// The supported guard surface mirrored for the compiler.
pub const guard_catalog = base.guard_catalog;
pub const route_match = base.route_match;
pub const type_pool = compiler.type_pool;
pub const type_key = compiler.type_key;
pub const type_env = compiler.type_env;
pub const type_checker = compiler.type_checker;
pub const strict_checker = compiler.strict_checker;
pub const effect_inference = compiler.effect_inference;
pub const pipeline = compiler.pipeline;
pub const bytecode_verifier = engine.bytecode_verifier;
pub const trace = engine.trace;
pub const file_io = engine.file_io;
pub const module_slots = base.module_slots;
pub const contract_diff = compiler.contract_diff;
pub const rule_registry = compiler.rule_registry;
pub const idiom_registry = compiler.idiom_registry;
pub const restriction_registry = compiler.restriction_registry;
pub const repair_intent = compiler.repair_intent;
pub const repair_validator = compiler.repair_validator;
pub const spec_discharge = compiler.spec_discharge;
pub const module_binding = engine.module_binding;
pub const module_manifest = engine.module_manifest;
pub const manifest_registry = compiler.manifest_registry;
pub const builtin_modules = engine.builtin_modules;
pub const security_events = engine.security_events;
pub const sqlite = engine.sqlite;
pub const sql_analysis = compiler.sql_analysis;
pub const modules = engine.modules;
pub const compat = base.compat;
pub const semantics = compiler.semantics;
pub const semantics_check = compiler.semantics_check;
pub const semantics_corpus = compiler.semantics_corpus;
pub const semantics_render = compiler.semantics_render;
pub const module_spec_render = compiler.module_spec_render;

// ============================================================================
// Stable public surface: primary types and entry points for embedding the
// engine. This is the curated API; keep it small and stable.
// ============================================================================
pub const JSValue = value.JSValue;
pub const Context = context.Context;
pub const GC = gc.GC;
pub const GCConfig = gc.GCConfig;
pub const Heap = heap.Heap;
pub const LockFreePool = pool.LockFreePool;
pub const Runtime = pool.LockFreePool.Runtime;
pub const Interpreter = interpreter.Interpreter;
pub const Opcode = bytecode.Opcode;
pub const FunctionBytecode = bytecode.FunctionBytecode;
pub const Atom = object.Atom;
pub const AtomTable = context.AtomTable;
/// Per-request cost accounting: the `Meter` a `Context` carries and the
/// `ModuleClass` buckets it charges against.
pub const CostMeter = context.cost_meter;
pub const HiddenClassIndex = object.HiddenClassIndex;
pub const HiddenClassPool = object.HiddenClassPool;
pub const JSObject = object.JSObject;
pub const NativeFn = object.NativeFn;
pub const InlineCache = object.InlineCache;
pub const JSString = string.JSString;
pub const StringTable = string.StringTable;
pub const createString = string.createString;
pub const statusTextFor = base.status_text.forCode;
pub const field_projection = base.field_projection;
pub const isReservedHeaderName = base.header_names.isReserved;
pub const isHeaderToken = base.header_names.isToken;
pub const isValidHeaderPair = base.header_names.isValidPair;
pub const decodeFormComponent = engine.decodeFormComponent;
pub const Parser = parser.Parser;
/// Read-only view over a parsed IR store, for walking a program without
/// holding the parser.
pub const IrView = parser.IrView;

// Proof-carrying evidence. The lowering that turns a parsed program into the
// small proof IR a consumer can re-derive over, and the translation witnesses
// code generation and the optimizer record on the way to final bytecode. These
// are producer surfaces: nothing here decides anything, and the acceptance
// kernel in `packages/proof-checker` never imports them.
pub const ProofIr = compiler.proof_ir.ProofIr;
pub const ProofIrNode = compiler.proof_ir.Node;
pub const ProofIrTag = compiler.proof_ir.Tag;
pub const ProofRule = compiler.proof_ir.Rule;
pub const ProofEvidence = compiler.proof_ir.Evidence;
pub const ProofEmission = compiler.proof_ir.Emission;
pub const ProofJump = compiler.proof_ir.Jump;
pub const lowerProofIr = compiler.proof_ir.lower;
pub const ProofResolver = compiler.proof_ir.Resolver;
pub const buildProofEvidence = compiler.proof_ir.buildEvidence;
pub const proofHasResultEvents = compiler.proof_ir.hasResultEvents;
pub const foldProofEvidence = compiler.proof_ir.foldEvidence;
pub const ProofFoldError = compiler.proof_ir.FoldError;
pub const compilerProofRuleAt = compiler.proof_ir.ruleAt;
pub const deriveProofResults = compiler.proof_ir.deriveResults;
pub const proofIrNodeDomain = compiler.proof_ir.node_domain;
pub const TranslationRecorder = engine.translation_witness.Recorder;
pub const TranslationRewrite = engine.translation_witness.Rewrite;
pub const TranslationRewriteKind = engine.translation_witness.RewriteKind;
pub const StripDiagnostic = base.source_diagnostics.StripDiagnostic;
pub const StripDiagnosticKind = base.source_diagnostics.StripDiagnosticKind;
/// The original source bytes against which diagnostics are rendered.
pub const SourceView = base.source_diagnostics.SourceView;
pub const SourcePosition = base.source_diagnostics.Position;
/// One syntax error the parser recorded. `DiagnosticProjection.writeParseErrors`
/// renders a list of them for a human.
pub const ParseError = parser.ParseError;
pub const SourceKind = engine.source_frontend.SourceKind;
pub const PrepareSourceError = engine.source_frontend.PrepareError;
pub const DirectCheckSource = engine.source_frontend.DirectCheckSource;
pub const DirectCheckOutcome = engine.source_frontend.DirectCheckOutcome;
pub const classifySourcePath = engine.source_frontend.classifyPath;
pub const prepareErrorForAdmissionFailure = engine.source_frontend.prepareErrorForAdmissionFailure;
pub const SourceObservationError = engine.source_frontend.SourceObservationError;
pub const checkSourceAdmission = engine.source_frontend.checkSourceAdmission;
pub const refuseUndeclaredTypes = engine.source_frontend.refuseUndeclaredTypes;
pub const sourceDiagnosticFromAdmission = engine.source_frontend.sourceDiagnosticFromAdmission;
pub const logAdmissionFailure = engine.source_frontend.logAdmissionFailure;
pub const formatAdmissionRefusal = engine.source_frontend.formatAdmissionRefusal;

/// Returns one accepted capability set. The module borrows `source_owner` and
/// must stop use before the owner is destroyed.
pub fn parsedModuleFromDirectCheck(
    source_owner: *DirectCheckSource,
) ?compiler.pipeline.ParsedModule {
    const capabilities = source_owner.acceptedCapabilities() orelse return null;
    var parsed = compiler.pipeline.ParsedModule.fromAdmittedParser(
        &source_owner.parser,
        capabilities.root,
        capabilities.atoms,
        source_owner.path,
    );
    parsed.scopes = &source_owner.parser.scopes;
    return parsed;
}

/// Return the borrowed contents of a 1-based source line without its newline.
/// Empty input and the empty line after a trailing newline are not lines.
pub fn sourceLine(source: []const u8, line: u32) ?[]const u8 {
    return base.source_line.get(source, line);
}

test "stable sourceLine preserves source line boundaries" {
    try std.testing.expect(sourceLine("content", 0) == null);
    try std.testing.expect(sourceLine("", 1) == null);

    const source = "first\n\nfinal";
    try std.testing.expectEqualStrings("first", sourceLine(source, 1).?);
    try std.testing.expectEqualStrings("", sourceLine(source, 2).?);
    try std.testing.expectEqualStrings("final", sourceLine(source, 3).?);
    try std.testing.expect(sourceLine(source, 4) == null);

    try std.testing.expectEqualStrings("", sourceLine("\ncontent", 1).?);
    try std.testing.expect(sourceLine("content\n", 2) == null);
}

test "direct check bridge returns one owner's accepted capabilities" {
    const source = "function directBridge(value: number): number { return value; }\n";
    var owner: DirectCheckSource = undefined;
    try owner.initInPlace(
        std.testing.allocator,
        std.testing.allocator,
        source,
        "handler.ts",
    );
    defer owner.deinit();

    const capabilities = owner.acceptedCapabilities() orelse
        return error.TestUnexpectedResult;
    const parsed = parsedModuleFromDirectCheck(&owner) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(capabilities.root, parsed.root);
    try std.testing.expect(std.meta.eql(capabilities.ir_view, parsed.ir_view));
    try std.testing.expect(parsed.atoms.? == capabilities.atoms);
    try std.testing.expect(parsed.type_store.? == capabilities.type_store);
    try std.testing.expectEqual(parser.NodeTag.program, parsed.ir_view.getTag(parsed.root).?);

    const Refusal = enum {
        recovered_admission_refused,
        parser_refused,
        terminal_admission_refused,
    };
    const cases = [_]struct {
        source: []const u8,
        expected: Refusal,
    }{
        .{
            .source = "const value: any = 1;\n",
            .expected = .recovered_admission_refused,
        },
        .{
            .source = "const broken = ;\n",
            .expected = .parser_refused,
        },
        .{
            .source = "/* unfinished",
            .expected = .terminal_admission_refused,
        },
    };
    for (cases) |case| {
        var refused: DirectCheckSource = undefined;
        try refused.initInPlace(
            std.testing.allocator,
            std.testing.allocator,
            case.source,
            "handler.ts",
        );
        defer refused.deinit();
        switch (case.expected) {
            .recovered_admission_refused => switch (refused.outcome().*) {
                .recovered_admission_refused => {},
                else => return error.TestUnexpectedResult,
            },
            .parser_refused => switch (refused.outcome().*) {
                .parser_refused => {},
                else => return error.TestUnexpectedResult,
            },
            .terminal_admission_refused => switch (refused.outcome().*) {
                .terminal_admission_refused => {},
                else => return error.TestUnexpectedResult,
            },
        }
        try std.testing.expect(parsedModuleFromDirectCheck(&refused) == null);
    }
}

pub const BytecodeCache = bytecode_cache.BytecodeCache;
pub const BytecodeOptimizer = bytecode_opt.BytecodeOptimizer;
pub const optimizeBytecode = bytecode_opt.optimizeBytecode;
pub const OptStats = bytecode_opt.OptStats;
pub const HandlerAnalyzer = handler_analyzer.HandlerAnalyzer;
pub const HandlerVerifier = handler_verifier.HandlerVerifier;
pub const findHandlerFunction = compiler.handler_function.findHandlerFunction;
pub const BoolChecker = bool_checker.BoolChecker;
pub const FlowChecker = flow_checker.FlowChecker;
pub const PathGenerator = path_generator.PathGenerator;
pub const TypePool = type_pool.TypePool;
pub const TypePoolError = type_pool.TypePoolError;
pub const TypeIndex = type_pool.TypeIndex;
pub const null_type_idx = type_pool.null_type_idx;
pub const parseTypeText = compiler.type_syntax_lowering.parseTypeText;
/// Structural identity of a type, for a consumer that needs to say two types
/// are the same without holding a pool index. The frozen-signature gate pins
/// every virtual-module export by this digest.
pub const typeDigest = type_key.typeDigest;
pub const TypeEnv = type_env.TypeEnv;
pub const ExportedSignatures = compiler.import_signatures.ExportedSignatures;
pub const FileImportSignatures = compiler.import_signatures.FileImportSignatures;
pub const TypeChecker = type_checker.TypeChecker;
pub const TypeDiagnostic = type_checker.Diagnostic;
pub const StrictChecker = strict_checker.StrictChecker;
pub const EffectAnalyzer = effect_inference.Analyzer;
pub const EffectRow = effect_inference.EffectRow;
pub const FunctionEffect = effect_inference.FunctionEffect;
pub const EffectFacts = effect_inference.EffectFacts;
pub const EffectFactsRef = effect_inference.EffectFactsRef;
pub const EffectFactsOptions = effect_inference.EffectFactsOptions;
pub const buildEffectFacts = effect_inference.buildEffectFacts;
pub const BytecodeVerifier = bytecode_verifier;
pub const ContractBuilder = contract_builder.ContractBuilder;
pub const HandlerContract = handler_contract.HandlerContract;
pub const CoreProfile = handler_contract.CoreProfile;
pub const SourceIdentity = handler_contract.SourceIdentity;

/// What a build proved about a handler: pure, read-only, stateless, retry-safe,
/// deterministic, and the rest. Curated alongside `HandlerContract` because it
/// is one of that type's fields, and every consumer that reads a contract reads
/// this - sixteen call sites across the runtime, the tools and the expert agent
/// reached `handler_contract` for it before it had a curated name.
pub const HandlerProperties = handler_contract.HandlerProperties;

pub const ContractProof = struct {
    pub const Level = contract_diff.ProofLevel;

    pub fn level(contract: *const HandlerContract) Level {
        return contract_diff.deriveProofLevel(contract);
    }
};

/// Stable identity of the analyzer policy linked into this build.
pub fn policyHash() [64]u8 {
    return rule_registry.policyHash();
}

/// Stable identity of every compiler-emitted diagnostic and its risk family.
pub fn diagnosticCatalogHash() [64]u8 {
    return compiler.diagnostic_catalog.catalogHash();
}

test "stable diagnosticCatalogHash exposes the compiler catalog identity" {
    const stable_hash = diagnosticCatalogHash();
    const catalog_hash = compiler.diagnostic_catalog.catalogHash();
    try std.testing.expectEqualStrings(&catalog_hash, &stable_hash);
}

test "stable policyHash exposes the policy registry identity" {
    const stable_hash = policyHash();
    const registry_hash = rule_registry.policyHash();
    try std.testing.expectEqualStrings(&registry_hash, &stable_hash);
}

/// Borrowed, read-only access to the analyzer rule catalog.
pub const PolicyCatalog = struct {
    pub const Category = rule_registry.RuleCategory;
    pub const Rule = rule_registry.RuleEntry;

    pub const SearchResults = rule_registry.SearchResults;

    pub fn rules() []const Rule {
        return &rule_registry.all_rules;
    }

    pub fn findByName(name: []const u8) ?*const Rule {
        return rule_registry.findByName(name);
    }

    pub fn findByCode(code: []const u8) ?*const Rule {
        return rule_registry.findByCode(code);
    }

    pub fn search(keyword: []const u8) SearchResults {
        return rule_registry.search(keyword);
    }

    pub fn isCanonicalProfileCode(code: []const u8) bool {
        return rule_registry.isCanonicalProfileCode(code);
    }

    /// Whether something actually discharges a rule's repair intent.
    ///
    /// A `RuleEntry.repair` names the primitive a repair would use; it does not
    /// say that one runs. `repair_validator` carries that as a per-intent
    /// status, and only `implemented` means a rewrite exists. Exposed here so a
    /// caller can tell "this rule has a canonical repair" from "this rule would
    /// have one" without reaching into the validator.
    pub fn repairIsImplemented(intent: rule_registry.RepairIntent) bool {
        const row = repair_validator.find(intent) orelse return false;
        return row.status == .implemented;
    }
};

test "stable PolicyCatalog exposes borrowed rule queries" {
    const rules = PolicyCatalog.rules();
    try std.testing.expectEqual(rule_registry.all_rules.len, rules.len);
    try std.testing.expect(rules.len >= 35);

    const first: *const PolicyCatalog.Rule = &rules[0];
    const category: PolicyCatalog.Category = first.category;
    try std.testing.expectEqual(first, PolicyCatalog.findByName(first.name).?);
    try std.testing.expectEqual(first, PolicyCatalog.findByCode(first.code).?);
    try std.testing.expectEqualStrings(first.category.label(), category.label());
    try std.testing.expect(PolicyCatalog.findByName("not-a-rule") == null);
    try std.testing.expect(PolicyCatalog.findByCode("ZTS9999") == null);

    const exact = PolicyCatalog.search(first.name);
    try std.testing.expect(exact.constSlice().len > 0);
    var found_first = false;
    for (exact.constSlice()) |rule| {
        if (rule == first) found_first = true;
    }
    try std.testing.expect(found_first);

    const all = PolicyCatalog.search("");
    try std.testing.expectEqual(rules.len, all.constSlice().len);
    const missing = PolicyCatalog.search("not-a-rule-or-description");
    try std.testing.expectEqual(@as(usize, 0), missing.constSlice().len);

    try std.testing.expect(PolicyCatalog.isCanonicalProfileCode("ZTS604"));
    try std.testing.expect(!PolicyCatalog.isCanonicalProfileCode("ZTS500"));
}

/// Stable identity of the idiom preference table linked into this build.
pub fn idiomTableHash() [64]u8 {
    return idiom_registry.tableHash();
}

/// Borrowed, read-only access to the idiom preference table.
pub const IdiomCatalog = struct {
    pub const Idiom = idiom_registry.IdiomEntry;

    pub fn idioms() []const Idiom {
        return &idiom_registry.entries;
    }

    pub fn findByRewriteRule(intentName: []const u8) ?*const Idiom {
        return idiom_registry.findByRewriteRule(intentName);
    }
};

/// Stable identity of the restriction matrix linked into this build.
pub fn restrictionMatrixHash() [64]u8 {
    return restriction_registry.matrixHash();
}

/// Borrowed, read-only access to the analyzer restriction matrix.
pub const RestrictionCatalog = struct {
    pub const Nature = restriction_registry.Nature;
    pub const Restriction = restriction_registry.RestrictionEntry;

    pub fn restrictions() []const Restriction {
        return &restriction_registry.entries;
    }

    pub fn findById(id: []const u8) ?*const Restriction {
        return restriction_registry.findById(id);
    }

    pub fn v1Count() usize {
        return restriction_registry.v1_count;
    }
};

test "stable policy metadata catalogs expose borrowed queries and hashes" {
    const idioms = IdiomCatalog.idioms();
    try std.testing.expectEqual(idiom_registry.entries.len, idioms.len);
    try std.testing.expect(idioms.len > 0);
    try std.testing.expect(IdiomCatalog.findByRewriteRule("drop_unused_index_alias") == null);
    try std.testing.expect(IdiomCatalog.findByRewriteRule("not-a-rewrite") == null);
    try std.testing.expectEqualStrings(&idiom_registry.tableHash(), &idiomTableHash());

    const restrictions = RestrictionCatalog.restrictions();
    try std.testing.expectEqual(restriction_registry.entries.len, restrictions.len);
    try std.testing.expect(restrictions.len > RestrictionCatalog.v1Count());
    const first: *const RestrictionCatalog.Restriction = &restrictions[0];
    const nature: RestrictionCatalog.Nature = first.nature;
    const found = RestrictionCatalog.findById(first.id) orelse
        return error.TestExpectedRestriction;
    try std.testing.expectEqual(first, found);
    try std.testing.expectEqualStrings(first.nature.label(), nature.label());
    try std.testing.expectEqual(restriction_registry.v1_count, RestrictionCatalog.v1Count());
    try std.testing.expect(RestrictionCatalog.findById("restriction.missing") == null);
    try std.testing.expectEqualStrings(
        &restriction_registry.matrixHash(),
        &restrictionMatrixHash(),
    );
}

/// Borrowed, read-only access to the ambient name table: the type and value
/// names a handler writes without importing them. Spec section 6 requires an
/// agent to be able to read this rather than memorize it.
pub const AmbientCatalog = struct {
    pub const Type = compiler.ambient_names.AmbientType;
    pub const Origin = compiler.ambient_names.TypeOrigin;

    pub fn typeNames() []const Type {
        return &compiler.ambient_names.types;
    }

    pub fn valueNames() []const []const u8 {
        return compiler.ambient_names.values;
    }
};

/// Borrowed, read-only access to spec section 8's grammar. Each production
/// carries where its enforcement happens, because the section is a structural
/// over-approximation by its own preamble and a client reading only the
/// productions would write programs this compiler refuses.
pub const GrammarCatalog = struct {
    pub const profile_id = compiler.grammar_registry.profile_id;
    pub const Production = compiler.grammar_registry.Production;
    pub const Enforcement = compiler.grammar_registry.Enforcement;

    pub fn productions() []const Production {
        return &compiler.grammar_registry.productions;
    }

    pub fn findByName(name: []const u8) ?*const Production {
        return compiler.grammar_registry.findByName(name);
    }
};

/// Identity of the complete published grammar, including each row's
/// enforcement metadata.
pub fn grammarHash() [64]u8 {
    return compiler.grammar_registry.grammarHash();
}

/// Identity of the complete executable semantics registry.
pub fn semanticsHash() [64]u8 {
    return compiler.semantics.semanticsHash();
}

/// Exact compiler identity for a source path.
pub fn sourceIdentityForPath(path: []const u8) SourceIdentity {
    return compiler.source_identity.forPath(path);
}

/// Content-addressed runtime cache key bound to the exact source language.
pub fn sourceCacheKey(source: []const u8, path: []const u8) bytecode_cache.CacheKey {
    const identity = sourceIdentityForPath(path);
    return BytecodeCache.cacheKeyWithIdentity(source, .{
        .core_profile_id = identity.core_profile.id(),
        .core_grammar_hash = identity.core_grammar_hash,
        .semantics_hash = identity.semantics_hash,
    });
}

test "stable GrammarCatalog exposes the productions and their enforcement points" {
    const rows = GrammarCatalog.productions();
    try std.testing.expectEqualStrings("zts-model-1", GrammarCatalog.profile_id);
    try std.testing.expectEqual(compiler.grammar_registry.productions.len, rows.len);
    const type_alias = GrammarCatalog.findByName("TypeAliasDecl") orelse
        return error.TestExpectedProduction;
    try std.testing.expectEqual(GrammarCatalog.Enforcement.check_time, type_alias.enforcement);
    try std.testing.expect(GrammarCatalog.findByName("MatchExpr") == null);
    try std.testing.expect(GrammarCatalog.findByName("NotAProduction") == null);
    try std.testing.expectEqualStrings(&compiler.grammar_registry.grammarHash(), &grammarHash());
    try std.testing.expectEqualStrings(&compiler.semantics.semanticsHash(), &semanticsHash());
}

test "stable source identity uses core grammar and semantics" {
    const ts = sourceIdentityForPath("handler.ts");
    try std.testing.expect(ts.isStamped());

    const source = "export function handler() { return true; }";
    try std.testing.expect(std.mem.eql(
        u8,
        &sourceCacheKey(source, "handler.ts"),
        &sourceCacheKey(source, "other.ts"),
    ));
}

test "direct check rejects fallback assert at the comma" {
    const source =
        \\function positive(n: number): number {
        \\  assert n > 0, 0;
        \\  return n;
        \\}
    ;
    var owner: DirectCheckSource = undefined;
    try owner.initCompileInPlace(
        std.testing.allocator,
        std.testing.allocator,
        source,
        "handler.ts",
    );
    defer owner.deinit();

    const errors = owner.parserErrors();
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expectEqualStrings("ZTS002", DiagnosticCatalog.parserCode(errors[0].kind));
    try std.testing.expectEqual(@as(u32, 2), errors[0].location.line);
    try std.testing.expectEqual(@as(u32, 15), errors[0].location.column);
    try std.testing.expectEqual(@as(u32, 53), errors[0].location.offset);
}

/// The canonical type serialization's published identity: what a client needs
/// to know before it caches a type digest and compares it to a later one. The
/// digest itself is `typeDigest` above.
pub const TypeSerialization = struct {
    pub const version = type_key.serialization_version;
    pub const digest_algorithm = type_key.digest_algorithm;
    pub const max_depth = type_key.max_depth;

    /// The canonical string a digest is taken over. Owned by the pool.
    pub const key = type_key.typeKey;
};

/// The most type parameters that one generic declaration takes.
pub const max_type_parameters = type_env.MAX_TYPE_PARAMS;

test "stable AmbientCatalog and TypeSerialization publish the registries behind them" {
    const type_names = AmbientCatalog.typeNames();
    try std.testing.expectEqual(compiler.ambient_names.types.len, type_names.len);
    try std.testing.expect(type_names.len > 0);
    const values = AmbientCatalog.valueNames();
    try std.testing.expectEqual(compiler.ambient_names.values.len, values.len);
    try std.testing.expect(values.len > 0);

    try std.testing.expectEqual(type_key.serialization_version, TypeSerialization.version);
    try std.testing.expectEqualStrings("sha256", TypeSerialization.digest_algorithm);
    try std.testing.expectEqual(type_key.max_depth, TypeSerialization.max_depth);
}

pub const DiagnosticProjection = diagnostic_projection;
/// The Result shape a diagnostic can carry beside its subject name.
pub const ResultShape = handler_verifier.ResultShape;
pub const DiagnosticCatalog = compiler.diagnostic_catalog;

test "DiagnosticProjection exposes stable tagged checker codes" {
    try std.testing.expectEqualStrings(
        "ZTS100",
        DiagnosticProjection.code(.boolean, .condition_not_boolean),
    );
    try std.testing.expectEqualStrings(
        "ZTS200",
        DiagnosticProjection.code(.type, .type_mismatch),
    );
    try std.testing.expectEqualStrings(
        "ZTS302",
        DiagnosticProjection.code(.verifier, .missing_return_path),
    );
    try std.testing.expectEqualStrings(
        "ZTS400",
        DiagnosticProjection.code(.flow, .secret_in_response),
    );
    try std.testing.expectEqualStrings(
        "ZTS600",
        DiagnosticProjection.code(.strict, .implicit_unknown),
    );
}
pub const SpecDiagnostic = handler_contract.SpecDiagnostic;
pub const writeContractJson = handler_contract.writeContractJson;
pub const HandlerPolicy = handler_policy.HandlerPolicy;
/// The policy a source parses to, or null when it does not parse. Expert tools
/// read `env.public` from it without reaching the internal `handler_policy` module.
pub const parsePolicyJsonOrNull = handler_policy.parsePolicyJsonOrNull;
/// The policy a source parses to, or the parse error. The expert refuses a change
/// set when the project policy does not parse. Caller calls `deinit`.
pub const parsePolicyJson = handler_policy.parsePolicyJson;
/// The names a `Proof<>` capsule and `requiredProperties` in `zttp.json` accept. Each is a boolean
/// field of `HandlerProperties`.
pub const v1_spec_names = compiler.spec_discharge.v1_spec_names;
/// A `did you mean` hint for an unknown property name, or a fixed fallback line. Caller frees.
pub const suggestionForUnknownProperty = compiler.spec_discharge.suggestionForUnknown;
pub const RuntimePolicy = handler_policy.RuntimePolicy;
pub const PolicyInput = policy.PolicyInput;
pub const PolicyResult = policy.PolicyResult;
pub const LocalPolicyChecker = policy.LocalPolicyChecker;
pub const PatternDispatchTable = bytecode.PatternDispatchTable;
pub const HandlerPattern = bytecode.HandlerPattern;
pub const HandlerFlags = bytecode.HandlerFlags;
pub const TraceRecorder = trace.TraceRecorder;
pub const TRACE_STATE_SLOT = trace.TRACE_STATE_SLOT;

/// Serialize a string as a JSON string literal, escaping per RFC 8259. Every
/// consumer that writes JSON by hand reached `json_utils` for this one function.
pub const writeJsonString = json_utils.writeJsonString;

/// The one length-framed SHA-256 encoding behind every stored identity hash:
/// `frame`, `field`, and `u64Field`.
pub const framed_hash = base.framed_hash;

/// Every virtual module linked into this build: the core built-ins plus any
/// explicitly registered extensions. Iterate it to register the module set.
pub const builtinModules = builtin_modules.all;

/// The specifier of the retired types module. A value import of it is refused
/// with ZTS053, as is its `import type` form.
pub const retired_types_module = base.module_specifier.retired_types_module;

/// The type text of the `error` field that the runtime stores when the export
/// `name` of `module` returns a Result: `string` or `unknown`. The checker reads
/// the same row, so an emitted `.d.ts` and the checker agree.
pub fn moduleResultErrorText(module: []const u8, name: []const u8) []const u8 {
    const row = compiler.module_result_errors.find(module, name) orelse return "unknown";
    return switch (row.error_type) {
        .string => "string",
        .unknown => "unknown",
    };
}

/// Union the capabilities every named module requires, resolved through the
/// registry linked into this build. The runtime compares the result against
/// an embedded contract's stored matrix to detect drift.
pub const computeCapabilityMatrix = builtin_modules.computeCapabilityMatrix;

/// Install the JavaScript global built-ins into a fresh context.
pub const initBuiltins = builtins.initBuiltins;

/// Resolve a predefined atom by name, for a caller holding a name but no
/// `AtomTable`.
pub const lookupPredefinedAtom = object.lookupPredefinedAtom;

/// Monotonic clock, for measuring elapsed time. Not comparable across
/// processes and unrelated to wall-clock time.
pub const monotonicNowNs = compat.monotonicNowNs;

/// Wall-clock time in milliseconds since the Unix epoch.
pub const realtimeNowMs = compat.realtimeNowMs;

/// Enumerate the failable paths a handler can take and report which are
/// covered.
pub const FaultCoverageChecker = fault_coverage.FaultCoverageChecker;

/// Read the `authenticated` property from the enumerated paths and the verifier
/// calls. Null means that it holds.
pub const authenticationRefusal = compiler.auth_coverage.refusal;

/// One finding from the handler verifier, with its location and kind.
/// Qualified because `Diagnostic` alone says nothing about which checker
/// produced it - compare `SpecDiagnostic` and `StripDiagnostic`.
pub const VerifierDiagnostic = handler_verifier.Diagnostic;

/// One finding from the flow checker, with its location and kind.
/// Qualified for the same reason as `VerifierDiagnostic`.
pub const FlowDiagnostic = flow_checker.Diagnostic;

/// Search for a concrete input that refutes a proof obligation.
pub const solveCounterexample = counterexample.solve;

/// Compare route patterns segment by segment. `:name` and `{name}` are
/// symmetric one-segment wildcards. `*` is literal, and trailing slashes are
/// significant.
pub const routePatternsMatch = route_match.pathsMatch;

test "stable routePatternsMatch preserves route pattern semantics" {
    try std.testing.expect(routePatternsMatch("/orders/:id", "/orders/42"));
    try std.testing.expect(!routePatternsMatch("/assets/*", "/assets/app.js"));
    try std.testing.expect(!routePatternsMatch("/orders", "/orders/"));
}

/// Classify a single SQL statement: which tables it touches and whether it
/// writes.
pub const analyzeSqlStatement = sql_analysis.analyzeStatement;

/// Render a module semantics spec as TypeScript.
pub const renderSpecTs = semantics_render.renderSpecTs;

/// The registry of installed extension manifests. `Registry` alone is too
/// generic for a surface this small, so the curated name says which registry.
pub const ManifestRegistry = manifest_registry.Registry;

/// Stable module-manifest data and identity operations used by tooling.
/// Parsed manifests own their strings and lists and retain the underlying
/// manifest's explicit `deinit` contract.
pub const ModuleMetadata = struct {
    pub const Error = module_manifest.ManifestError;
    pub const Manifest = module_manifest.Manifest;
    pub const Export = module_manifest.Export;
    pub const ContractExtractionRule = module_manifest.ContractExtractionRule;
    pub const CapabilityDeclaration = module_manifest.CapabilityDeclaration;

    /// Parse a module manifest from its on-disk JSON form. The result owns its
    /// strings and lists; call `deinit`.
    pub const parse = module_manifest.parse;

    pub fn builtinRegistryHash() [64]u8 {
        return module_manifest.registryHashFromBindings(&builtin_modules.all);
    }

    /// Canonical identity of one native binding's declared authority surface.
    pub fn nativeBindingDigest(binding: anytype) [32]u8 {
        return module_manifest.bindingDigest(binding);
    }
};

test "stable ModuleMetadata exposes manifest types and builtin registry identity" {
    const source =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stable-metadata",
        \\  "requiredCapabilities": ["clock"],
        \\  "exports": [{
        \\    "name": "fetch",
        \\    "effect": "read",
        \\    "returns": "string",
        \\    "failureSeverity": "none",
        \\    "contractExtractions": [{"category": "fetch_host"}]
        \\  }]
        \\}
    ;

    var manifest: ModuleMetadata.Manifest = try ModuleMetadata.parse(std.testing.allocator, source);
    defer manifest.deinit(std.testing.allocator);

    const capability: ModuleMetadata.CapabilityDeclaration = manifest.required_capabilities.items[0];
    const export_entry: ModuleMetadata.Export = manifest.exports.items[0];
    const rule: ModuleMetadata.ContractExtractionRule = export_entry.contract_extractions.items[0];
    const parse_error: ModuleMetadata.Error = error.InvalidJson;

    try std.testing.expectEqualStrings("zttp-ext:stable-metadata", manifest.specifier);
    try std.testing.expectEqual(module_binding.ModuleCapability.clock, capability.effective);
    try std.testing.expectEqualStrings("fetch", export_entry.name);
    try std.testing.expectEqual(module_binding.ContractCategory.fetch_host, rule.category);
    try std.testing.expectEqual(error.InvalidJson, parse_error);

    const stable_hash = ModuleMetadata.builtinRegistryHash();
    const internal_hash = module_manifest.registryHashFromBindings(&builtin_modules.all);
    try std.testing.expectEqualStrings(&internal_hash, &stable_hash);
}

/// A single author-facing repair proposal, as produced by the analyzer and
/// consumed by the expert agent and the canonicalizer.
pub const RepairIntent = repair_intent.RepairIntent;

/// Stable access to the repair validator registry and its independent
/// application check. The catalog is borrowed and read-only.
pub const RepairPolicy = struct {
    pub const Validator = repair_validator.Row;
    pub const Discharge = repair_validator.Discharge;
    pub const MigrationSourceInput = repair_validator.MigrationSourceInput;
    pub const MigrationTypedDiagnosticEvidence = repair_validator.MigrationTypedDiagnosticEvidence;
    pub const CandidateAuthority = repair_validator.CandidateAuthority;
    pub const migrationSourceDigest = repair_validator.migrationSourceDigest;

    pub fn validators() []const Validator {
        return &repair_validator.rows;
    }

    pub fn findValidator(intent: RepairIntent) ?Validator {
        return repair_validator.find(intent);
    }

    pub fn isGradable(intent: RepairIntent) bool {
        return repair_validator.gradable(intent);
    }

    /// Allocating and fallible because M2 parses both sides. Every other
    /// method is total; the allocator is here for the one that compares trees.
    pub fn validateApplication(
        allocator: std.mem.Allocator,
        intent: RepairIntent,
        original: []const u8,
        repaired: []const u8,
        line: u32,
    ) error{OutOfMemory}!Discharge {
        return repair_validator.validateApplication(allocator, intent, original, repaired, line);
    }

    pub fn validateMigrationApplication(
        allocator: std.mem.Allocator,
        intent: RepairIntent,
        original: []const u8,
        repaired: []const u8,
        input: MigrationSourceInput,
    ) error{OutOfMemory}!Discharge {
        return repair_validator.validateMigrationApplication(allocator, intent, original, repaired, input);
    }

    pub fn validateSpanApplication(
        allocator: std.mem.Allocator,
        intent: RepairIntent,
        diagnostic_code: []const u8,
        original_source: []const u8,
        repaired_source: []const u8,
        start_offset: usize,
        end_offset: usize,
        original_snapshot: []const u8,
        replacement: []const u8,
        line: u32,
    ) error{OutOfMemory}!Discharge {
        return repair_validator.validateSpanApplication(
            allocator,
            intent,
            diagnostic_code,
            original_source,
            repaired_source,
            start_offset,
            end_offset,
            original_snapshot,
            replacement,
            line,
        );
    }

    pub fn validateSpanApplicationWithSource(
        allocator: std.mem.Allocator,
        intent: RepairIntent,
        diagnostic_code: []const u8,
        original_source: []const u8,
        repaired_source: []const u8,
        start_offset: usize,
        end_offset: usize,
        original_snapshot: []const u8,
        replacement: []const u8,
        line: u32,
        candidate: CandidateAuthority,
    ) error{OutOfMemory}!Discharge {
        return repair_validator.validateSpanApplicationWithSource(
            allocator,
            intent,
            diagnostic_code,
            original_source,
            repaired_source,
            start_offset,
            end_offset,
            original_snapshot,
            replacement,
            line,
            candidate,
        );
    }
};

test "stable RepairPolicy exposes validator catalog and discharge" {
    const validators = RepairPolicy.validators();
    try std.testing.expectEqual(repair_validator.rows.len, validators.len);
    try std.testing.expect(validators.len > 0);

    const first: RepairPolicy.Validator = validators[0];
    const found = RepairPolicy.findValidator(first.intent) orelse
        return error.TestExpectedRepairValidator;
    try std.testing.expectEqual(first.intent, found.intent);
    try std.testing.expectEqual(first.method, found.method);
    try std.testing.expectEqual(first.status, found.status);

    try std.testing.expect(RepairPolicy.isGradable(.replace_let_with_const));
    try std.testing.expect(!RepairPolicy.isGradable(.add_trailing_return));

    const accepted: RepairPolicy.Discharge = try RepairPolicy.validateApplication(
        std.testing.allocator,
        .replace_let_with_const,
        "let value = 1;\n",
        "const value = 1;\n",
        1,
    );
    try std.testing.expectEqual(RepairPolicy.Discharge.equivalent, accepted);

    const refused = try RepairPolicy.validateApplication(
        std.testing.allocator,
        .replace_let_with_const,
        "let value = 1;\n",
        "let value = 2;\n",
        1,
    );
    switch (refused) {
        .not_law_shape => |reason| try std.testing.expect(reason.len > 0),
        else => return error.TestExpectedRepairRefusal,
    }

    const unimplemented = try RepairPolicy.validateApplication(
        std.testing.allocator,
        .add_trailing_return,
        "function handler() {}\n",
        "function handler() { return null; }\n",
        1,
    );
    switch (unimplemented) {
        .no_validator => {},
        else => return error.TestExpectedMissingRepairValidator,
    }
}

/// Version information
pub const version = struct {
    pub const string = "0.28.0";
};

/// Create a new standalone context (not pooled)
pub fn createContext(allocator: std.mem.Allocator, gc_config: GCConfig) !*Context {
    const gc_state = try allocator.create(GC);
    errdefer allocator.destroy(gc_state);

    // Initialize heap before GC so errdefer tears down GC (which frees tenured
    // blocks via heap_ptr) before heap_state.deinit() destroys the backing heap.
    const heap_state = try allocator.create(heap.Heap);
    errdefer allocator.destroy(heap_state);
    heap_state.* = heap.Heap.init(allocator, .{});
    errdefer heap_state.deinit();

    gc_state.* = try GC.init(allocator, gc_config);
    errdefer gc_state.deinit();
    gc_state.setHeap(heap_state);

    return try Context.init(allocator, gc_state, .{});
}

/// Destroy a standalone context
pub fn destroyContext(ctx: *Context) void {
    const allocator = ctx.allocator;
    const gc_state = ctx.gc_state;
    const heap_state = gc_state.heap_ptr;
    ctx.deinit();
    gc_state.deinit();
    if (heap_state) |h| {
        h.deinit();
        allocator.destroy(h);
    }
    allocator.destroy(gc_state);
}

// Run all module tests
test {
    std.testing.refAllDecls(@This());
}

// The parity gate and modules/internal/compiler.zig are anchored in
// engine_root.zig, the module that owns them.

test "version" {
    // The value is checked against VERSION by the release-check drift test.
    _ = try std.SemanticVersion.parse(version.string);
}

test "ContractProof projects proof metadata through the stable surface" {
    var contract = handler_contract.emptyContract("handler.ts");

    try std.testing.expectEqual(ContractProof.Level.none, ContractProof.level(&contract));

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = true,
        .unreachable_code = false,
        .bytecode_verified = true,
    };
    contract.properties = .{
        .pure = true,
        .read_only = true,
        .stateless = true,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = false,
    };

    try std.testing.expectEqual(ContractProof.Level.complete, ContractProof.level(&contract));

    contract.env.dynamic = true;
    contract.properties.?.pure = false;

    try std.testing.expectEqual(ContractProof.Level.partial, ContractProof.level(&contract));
}

test "create and destroy context" {
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();

    const allocator = test_arena.allocator();
    const ctx = try createContext(allocator, .{ .nursery_size = 4096 });
    defer destroyContext(ctx);

    try std.testing.expect(ctx.sp == 0);
}
