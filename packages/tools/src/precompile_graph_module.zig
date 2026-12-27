//! The checks of one module of a loaded import graph. `zts compile` and the
//! graph checks of `zts check` both call `checkGraphModule`, so the two report
//! the same refusals.

const std = @import("std");
const builtin = @import("builtin");
const pcc = @import("zttp_proof_checker");
const zts = @import("zts");
const diagnostic_catalog = zts.DiagnosticCatalog;
const ir = zts.parser;
const HandlerPolicy = zts.HandlerPolicy;
const json_diag = @import("json_diagnostics.zig");
const imports_mod = @import("precompile_imports.zig");
const virtual_imports_mod = @import("precompile_virtual_imports.zig");
const VirtualImportDiagnostic = virtual_imports_mod.VirtualImportDiagnostic;
const validateVirtualModuleImports = virtual_imports_mod.validateVirtualModuleImports;
const contract_mod = @import("precompile_contract.zig");
const stderr_mod = @import("precompile_stderr.zig");
const debugPrint = stderr_mod.debugPrint;
const findHandlerFunction = zts.findHandlerFunction;

/// Resolves a call site to a row of the acceptance kernel's guard catalog.
///
/// The row index is what the proof IR carries. The consumer looks the row up in
/// its own table, so nothing the producer writes about the module, the export,
/// or the argument position is taken as an answer.
pub const GuardResolver = struct {
    checker: ?*const zts.StrictChecker,
    view: zts.parser.IrView,
    atoms: *zts.AtomTable,

    fn resolve(context: *const anyopaque, node: zts.parser.ir.NodeIndex) ?u32 {
        const self: *const GuardResolver = @ptrCast(@alignCast(context));
        const checker = self.checker orelse return null;
        const call = self.view.getCall(node) orelse return null;
        const imported = checker.importedFunctionForCallee(call.callee) orelse return null;
        const index = pcc.residual.lookupIndex(imported.module, imported.name, 0) orelse return null;
        if (call.args_count == 0) return null;
        const argument = self.view.getListIndex(call.args_start, 0);
        // A compiler-visible argument keeps the static path and pays no residual
        // lookup. Only what the compiler could not resolve becomes an obligation.
        if (checker.isLiteralOrStaticTemplate(argument)) return null;
        return index;
    }

    pub fn resolver(self: *const GuardResolver) zts.ProofResolver {
        return .{ .context = self, .resolve = resolve, .atoms = self.atoms };
    }
};

pub const CompileOptions = struct {
    emit_verify: bool = false,
    emit_contract: bool = false,
    strict: bool = true,
    policy: ?HandlerPolicy = null,
    sql_schema_path: ?[]const u8 = null,
    generate_tests: bool = false,
    /// Partner virtual-module manifests registered for this compile.
    /// The registry must outlive the call.
    manifest_registry: ?*const zts.ManifestRegistry = null,
    /// Capture the canonical proof IR and the translation witnesses. Off by
    /// default: recording costs a null check per emitted node and an owned copy
    /// of the witness arrays, and only a caller producing a certificate needs
    /// them.
    emit_proof_evidence: bool = false,
};

/// What the checks of one graph module leave for the caller. The contract
/// build folds the two state facts over the whole graph.
pub const GraphModuleChecks = struct {
    verify_failed: bool = false,
    has_module_mutation: bool = false,
    unresolved_route_dispatch: bool = false,
    /// The proof evidence of this module, when the caller asked for it. The
    /// caller owns it.
    evidence: ?zts.ProofEvidence = null,
    /// The node of each ZTS310 finding that the verifier made in this module, so
    /// a flow finding at the same node is not reported a second time. The caller
    /// frees it with `deinit`.
    mutation_nodes: []const ir.NodeIndex = &.{},

    pub fn deinit(self: *GraphModuleChecks, allocator: std.mem.Allocator) void {
        allocator.free(self.mutation_nodes);
        self.mutation_nodes = &.{};
        if (self.evidence) |*evidence| {
            evidence.deinit();
            self.evidence = null;
        }
    }
};

/// Print the text that a checker writes for its diagnostics.
pub fn printGraphDiagnostics(
    allocator: std.mem.Allocator,
    owner: anytype,
    comptime formatFn: anytype,
    view: zts.SourceView,
) void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    formatFn(owner, view, &writer.writer) catch {};
    if (writer.written().len > 0) debugPrint("{s}", .{writer.written()});
}

pub fn writeVerifierDiagnostics(verifier: *const zts.HandlerVerifier, view: zts.SourceView, writer: *std.Io.Writer) !void {
    try zts.DiagnosticProjection.writeAll(.verifier, view, verifier.getDiagnostics(), verifier.ir_view, writer);
}

/// The reason that `foldProofEvidence` refused a graph, in the words of the build.
pub fn foldRefusalMessage(buffer: []u8, err: error{ ModuleNotClassified, GraphResultLimit, OutOfMemory, ProgramTooDeep }) []const u8 {
    return std.fmt.bufPrint(buffer, "the proof evidence of the module graph does not fold: {s}", .{switch (err) {
        error.ModuleNotClassified => "a module holds a Result binding that the proof IR cannot classify",
        error.GraphResultLimit => "the modules bind more Results than one certificate carries",
        error.OutOfMemory => "out of memory",
        error.ProgramTooDeep => "a module nests deeper than the proof IR walk",
    }}) catch "the proof evidence of the module graph does not fold";
}

/// Where `checkGraphModule` reports when its caller is a check. A check reports
/// each finding as a coded diagnostic with the file at fault and keeps going to
/// the next stage of that module, where the build prints to stderr and stops.
/// The caller reads the counts after the call.
pub const GraphSink = struct {
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(json_diag.JsonDiagnostic),
    json_mode: bool,
    bool_errors: u32 = 0,
    bool_warnings: u32 = 0,
    type_errors: u32 = 0,
    strict_errors: u32 = 0,
    strict_warnings: u32 = 0,
    strict_advisories: u32 = 0,
    verify_errors: u32 = 0,
    verify_warnings: u32 = 0,
    link_errors: u32 = 0,

    pub fn errorTotal(self: *const GraphSink) u32 {
        return self.bool_errors + self.type_errors + self.strict_errors + self.verify_errors + self.link_errors;
    }

    /// Append one checker diagnostic of a module. Its position is read against
    /// the source of that module.
    pub fn appendChecker(
        self: *GraphSink,
        comptime source: zts.DiagnosticProjection.Source,
        diag: anytype,
        view: zts.IrView,
        path: []const u8,
        text: []const u8,
    ) !void {
        var projected = (try json_diag.fromCheckerDiagnostic(self.allocator, source, diag, view, path)) orelse return;
        errdefer projected.deinit(self.allocator);
        try self.place(&projected, path, text);
        try self.diagnostics.append(self.allocator, projected);
    }

    pub fn appendUnexportedType(
        self: *GraphSink,
        path: []const u8,
        text: []const u8,
        specifier: []const u8,
        imported: []const u8,
        offset: u32,
    ) !void {
        const token = zts.parser.type_syntax.tokenAtOffset(text, offset);
        const location = token.location();
        const message = try self.allocator.print(
            "module '{s}' does not export type '{s}'",
            .{ specifier, imported },
        );
        var projected: json_diag.JsonDiagnostic = .{
            .code = diagnostic_catalog.parserCode(.unexported_type_import),
            .severity = "error",
            .message = message,
            .message_owned = true,
            .file = path,
            .line = location.line,
            .column = location.column,
            .start_offset = location.offset,
            .end_offset = location.end_offset,
            .suggestion = "import a type that the module exports",
        };
        errdefer projected.deinit(self.allocator);
        try self.place(&projected, path, text);
        try self.diagnostics.append(self.allocator, projected);
        self.type_errors += 1;
        if (!self.json_mode and !builtin.is_test) {
            debugPrint("{s}:{d}:{d}: {s} {s}\n", .{
                path,
                projected.line,
                projected.column,
                projected.code,
                projected.message,
            });
        }
    }

    /// Give a diagnostic its own copy of the path, and read its position
    /// against the source text.
    fn place(self: *GraphSink, projected: *json_diag.JsonDiagnostic, path: []const u8, text: []const u8) !void {
        projected.file = try self.allocator.dupe(u8, path);
        projected.file_owned = true;
        const mapped = (zts.SourceView{ .text = text, .normalize_positions = true }).position(projected.line, projected.column);
        projected.line = mapped.line;
        projected.column = mapped.column;
    }

    /// Append the coded refusal of a module that cannot join the program, and
    /// count it.
    pub fn appendLink(self: *GraphSink, kind: diagnostic_catalog.DriverKind, path: []const u8, message: []const u8) !void {
        const owned_message = try self.allocator.dupe(u8, message);
        var refusal: json_diag.JsonDiagnostic = .{
            .code = diagnostic_catalog.driverCode(kind),
            .severity = "error",
            .message = owned_message,
            .file = path,
            .line = 1,
            .column = 1,
            .suggestion = null,
            .message_owned = true,
        };
        errdefer refusal.deinit(self.allocator);
        refusal.file = try self.allocator.dupe(u8, path);
        refusal.file_owned = true;
        try self.diagnostics.append(self.allocator, refusal);
        self.link_errors += 1;
        if (!self.json_mode and !builtin.is_test) debugPrint("{s}: {s} {s}\n", .{ path, refusal.code, message });
    }
};

/// Run on one module of a loaded graph the checks that the single-module path
/// runs on its only module: virtual import validation, the boolean, type, and
/// strict checks, the verifier, and the bytecode verifier. `graph_index`
/// identifies the module in the graph. Analysis-only modules skip runtime checks.
///
/// A dependency has no handler, so it gets the module verifier. It is exempt
/// from ZTS061 alone, because a dependency exports functions by nature, and it
/// may not hold a top-level `assert`: a failed one ends module initialization
/// and leaves the later exports undefined.
///
/// With no `sink` the findings print to stderr and the first refusal returns an
/// error, as the build needs. With a `sink` each finding is a coded diagnostic,
/// the boolean, type, and strict stages all report before the refusal, and an
/// error that the sink counted needs no message from the caller.
pub fn checkGraphModule(
    allocator: std.mem.Allocator,
    graph: *const zts.modules.ModuleGraph,
    compile_result: *const zts.modules.CompileResult,
    graph_index: zts.modules.module_graph.ModuleIndex,
    atoms: *zts.AtomTable,
    exports: *zts.ExportedSignatures,
    opts: CompileOptions,
    sink: ?*GraphSink,
) !GraphModuleChecks {
    const runtime_position = graph.runtimePosition(graph_index);
    const is_entry = runtime_position == graph.execution_order.len - 1;
    const module = &graph.module_list.items[graph_index];
    const compile_position = compile_result.positionOfModule(graph_index) orelse return error.AnalysisPassIncomplete;
    const parser = &compile_result.parsers[compile_position];
    const compiled = &compile_result.modules[compile_position];
    const root = compiled.root;
    const view = zts.IrView.fromIRStore(&parser.nodes, &parser.constants);
    var diag_view = zts.SourceView.of(module.source);
    diag_view.name = module.path;
    diag_view.normalize_positions = true;

    var import_diagnostic: ?VirtualImportDiagnostic = null;
    validateVirtualModuleImports(view, atoms, module.path, if (sink != null) &import_diagnostic else null) catch |err| {
        if (sink) |s| {
            s.link_errors += 1;
            if (s.json_mode) if (import_diagnostic) |found| {
                var projected = try virtual_imports_mod.virtualImportJsonDiagnostic(allocator, found, module.path);
                errdefer projected.deinit(allocator);
                try s.place(&projected, module.path, module.source);
                try s.diagnostics.append(allocator, projected);
            };
        }
        return err;
    };

    // What this module knows of its file imports: the signature or value type
    // that the checked target module exports under the imported name, or none.
    var link_arena = std.heap.ArenaAllocator.init(allocator);
    defer link_arena.deinit();
    const file_imports = try contract_mod.fileImportSignaturesWithTypes(
        link_arena.allocator(),
        graph,
        module.path,
        view,
        atoms,
        exports,
        &parser.type_store,
    );

    var parsed = zts.pipeline.ParsedModule.fromTypedExisting(view, root, atoms, &parser.type_store);
    parsed.scopes = &parser.scopes;
    var analysis: zts.pipeline.ModuleAnalysisSession = .{};
    try analysis.initFull(allocator, parsed, .{
        .source_types = .{ .direct = module.path },
        .strict = opts.strict,
        .manifest_registry = opts.manifest_registry,
        .policy_sections = if (opts.policy) |*configured| configured.declaredSections() else .{},
        .select_verifier = opts.emit_verify and runtime_position != null,
        .select_flow = false,
        .allow_raw_exported_boundary = !is_entry,
        .file_import_signatures = &file_imports,
    });
    defer analysis.deinit();
    try analysis.complete();
    const resolved = try analysis.resolvedForReport();

    // A file import with no type that crosses a module would hand the later
    // checks a value they cannot read, so the build stops here.
    const untyped_checker = if (resolved.type_checker) |*checker| checker else return error.AnalysisPassIncomplete;
    if (untyped_checker.firstUntypedFileImport()) |name| {
        if (sink) |s| {
            const message = try allocator.print(imports_mod.untyped_import_format, .{name});
            defer allocator.free(message);
            try s.appendLink(.file_import_untyped, module.path, message);
        } else if (!builtin.is_test) debugPrint("{s}: " ++ imports_mod.untyped_import_format ++ "\n", .{ module.path, name });
        analysis.refuseResolution();
        return error.FileImportUntyped;
    }

    try reportModuleSoundness(allocator, &analysis, resolved, sink, view, module, diag_view);

    if (!is_entry) {
        const checker = if (resolved.type_checker) |*checker| checker else return error.AnalysisPassIncomplete;
        try checker.recordExportedSignatures(root, module.path, exports);
    }

    var checks: GraphModuleChecks = .{};
    errdefer checks.deinit(allocator);
    if (opts.emit_verify and runtime_position != null) {
        try verifyModule(allocator, &analysis, sink, view, root, module, diag_view, is_entry, &checks);
        if (checks.verify_failed) return checks;
    }

    if (runtime_position != null) {
        try verifyModuleBytecode(module.path, &compiled.func);

        if (opts.emit_proof_evidence) {
            checks.evidence = try moduleProofEvidence(
                allocator,
                view,
                root,
                &compile_result.recorders[compile_position],
                if (resolved.strict_checker) |*checker| checker else null,
                atoms,
                module.path,
                is_entry,
            );
        }
    }
    return checks;
}

/// The boolean, type, and strict stages of one module. With no sink the first
/// stage with an error refuses the module. With a sink all three stages report
/// before the refusal.
fn reportModuleSoundness(
    allocator: std.mem.Allocator,
    analysis: *zts.pipeline.ModuleAnalysisSession,
    resolved: *zts.pipeline.ResolvedModule,
    sink: ?*GraphSink,
    view: zts.IrView,
    module: *const zts.modules.module_graph.Module,
    diag_view: zts.SourceView,
) !void {
    // One message per node: a boolean or strict diagnostic under a node that
    // has a type error repeats it.
    if (sink != null) resolved.dropRepeatsOfTypeErrors();

    const bool_diags = resolved.boolDiagnostics();
    if (sink) |s| {
        s.bool_errors += @intCast(resolved.bool_error_count);
        s.bool_warnings += @intCast(bool_diags.len -| resolved.bool_error_count);
        if (s.json_mode) {
            for (bool_diags) |diag| try s.appendChecker(.boolean, diag, view, module.path, module.source);
        } else if (bool_diags.len > 0 and !builtin.is_test) {
            printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatBoolDiagnostics, diag_view);
        }
    } else {
        if (bool_diags.len > 0 and !builtin.is_test) {
            debugPrint("\n", .{});
            printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatBoolDiagnostics, diag_view);
            debugPrint("{d} boolean check error(s), {d} warning(s)\n", .{
                resolved.bool_error_count,
                bool_diags.len - resolved.bool_error_count,
            });
        }
        if (resolved.bool_error_count > 0) {
            analysis.refuseResolution();
            if (!builtin.is_test) debugPrint("\nBoolean check failed for {s}\n", .{module.path});
            return error.SoundModeViolation;
        }
    }

    if (sink) |s| {
        s.type_errors += @intCast(resolved.typeErrorCount());
        if (s.json_mode) {
            for (resolved.typeDiagnostics()) |diag| try s.appendChecker(.type, diag, view, module.path, module.source);
        } else if (resolved.typeDiagnostics().len > 0 and !builtin.is_test) {
            printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatTypeDiagnostics, diag_view);
        }
    } else {
        if (resolved.typeDiagnostics().len > 0 and !builtin.is_test) {
            printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatTypeDiagnostics, diag_view);
        }
        if (resolved.typeErrorCount() > 0) {
            analysis.refuseResolution();
            if (!builtin.is_test) debugPrint("\nType check failed for {s}\n", .{module.path});
            return error.SoundModeViolation;
        }
    }

    if (resolved.strict_checker != null) {
        const strict_diags = resolved.strictDiagnostics();
        if (sink) |s| {
            s.strict_errors += @intCast(resolved.strict_error_count);
            for (strict_diags) |diag| {
                switch (diag.severity) {
                    .err => {},
                    .warning => s.strict_warnings += 1,
                    .advisory => s.strict_advisories += 1,
                }
                if (s.json_mode) try s.appendChecker(.strict, diag, view, module.path, module.source);
            }
            if (!s.json_mode and strict_diags.len > 0 and !builtin.is_test) {
                printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatStrictDiagnostics, diag_view);
            }
        } else {
            if (strict_diags.len > 0 and !builtin.is_test) {
                printGraphDiagnostics(allocator, resolved, zts.pipeline.ResolvedModule.formatStrictDiagnostics, diag_view);
            }
            if (resolved.strict_error_count > 0) {
                analysis.refuseResolution();
                if (!builtin.is_test) debugPrint("\nStrict check failed for {s}\n", .{module.path});
                return error.SoundModeViolation;
            }
        }
    }
    if (sink) |s| {
        if (s.bool_errors + s.type_errors + s.strict_errors > 0) {
            analysis.refuseResolution();
            return error.SoundModeViolation;
        }
    }
}

/// The verifier stage of one module. It puts what the verifier found into
/// `checks`.
fn verifyModule(
    allocator: std.mem.Allocator,
    analysis: *zts.pipeline.ModuleAnalysisSession,
    sink: ?*GraphSink,
    view: zts.IrView,
    root: ir.NodeIndex,
    module: *const zts.modules.module_graph.Module,
    diag_view: zts.SourceView,
    is_entry: bool,
    checks: *GraphModuleChecks,
) !void {
    const handler_fn = if (is_entry) findHandlerFunction(view, root) else null;
    const facts = try analysis.facts();
    var error_count: u32 = 0;
    var ran = false;
    if (is_entry) {
        if (handler_fn) |hf| {
            try analysis.prepareChecked(hf, .{ .module_facts = facts });
            error_count = try analysis.runVerifier(hf);
            ran = true;
        } else if (!builtin.is_test) {
            debugPrint("Warning: no handler function found for verification\n", .{});
        }
    } else {
        error_count = try analysis.runModuleVerifier(.{ .module_facts = facts });
        ran = true;
    }
    if (ran) {
        const checked = analysis.checkedModule() orelse return error.AnalysisPassIncomplete;
        const diags = checked.verifierDiagnostics();
        if (sink) |s| {
            s.verify_errors += error_count;
            s.verify_warnings += @intCast(diags.len -| error_count);
            if (s.json_mode) {
                for (diags) |diag| try s.appendChecker(.verifier, diag, view, module.path, module.source);
            } else if (diags.len > 0 and !builtin.is_test) {
                printGraphDiagnostics(allocator, &checked.verifier, writeVerifierDiagnostics, diag_view);
            }
        } else if (diags.len > 0 and !builtin.is_test) {
            debugPrint("\n", .{});
            printGraphDiagnostics(allocator, &checked.verifier, writeVerifierDiagnostics, diag_view);
            debugPrint("{d} error(s), {d} warning(s)\n", .{ error_count, diags.len - error_count });
        }
        var mutation_nodes: std.ArrayList(ir.NodeIndex) = .empty;
        errdefer mutation_nodes.deinit(allocator);
        for (diags) |diag| {
            if (diag.kind == .module_scope_mutation) try mutation_nodes.append(allocator, diag.node);
        }
        checks.mutation_nodes = try mutation_nodes.toOwnedSlice(allocator);
        checks.has_module_mutation = checked.verifier.has_module_mutation;
        checks.unresolved_route_dispatch = checked.verifier.unresolved_route_dispatch;
        if (error_count > 0) {
            if (sink == null and !builtin.is_test) debugPrint("\nVerification failed for {s}\n", .{module.path});
            checks.verify_failed = true;
        }
    }
}

/// Verify the bytecode of one module. A refusal prints the module path.
pub fn verifyModuleBytecode(module_path: []const u8, func: *const zts.FunctionBytecode) !void {
    const verified = zts.BytecodeVerifier.verify(func);
    if (!verified.valid) {
        debugPrint("Bytecode verification failed for {s} at offset {d}: {s}\n", .{
            module_path,
            verified.offset,
            verified.message,
        });
        return error.BytecodeVerificationFailed;
    }
}

/// The proof evidence of one module of a loaded graph. The proof IR of this
/// module is lowered from the parse that code generation just walked, while its
/// witnesses still name parser nodes. A dependency has no handler. Its guards
/// resolve against its own strict checker, so the resolver and the module stay
/// together. The caller owns the evidence.
pub fn moduleProofEvidence(
    allocator: std.mem.Allocator,
    view: zts.IrView,
    root: ir.NodeIndex,
    recorder: *zts.TranslationRecorder,
    strict_checker: ?*const zts.StrictChecker,
    atoms: *zts.AtomTable,
    module_path: []const u8,
    is_entry: bool,
) !zts.ProofEvidence {
    recorder.check() catch |err| {
        debugPrint("{s}: translation evidence is incomplete ({s}); refusing to emit a proof certificate\n", .{ module_path, @errorName(err) });
        return error.TranslationWitnessIncomplete;
    };
    const handler_source: ?ir.NodeIndex = if (is_entry) findHandlerFunction(view, root) else null;
    var guard_resolver = GuardResolver{
        .checker = strict_checker,
        .view = view,
        .atoms = atoms,
    };
    return zts.buildProofEvidence(
        allocator,
        view,
        root,
        handler_source,
        recorder,
        guard_resolver.resolver(),
    );
}
