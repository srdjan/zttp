//! The facts that a driver reads from its own analysis and writes on a
//! contract: the path analysis, the fault coverage stamp, the verifier facts,
//! and the writes to state that outlives a request. `zts check` and
//! `zts compile` both take them from here.

const std = @import("std");
const zts = @import("zts");
const ir = zts.parser;
const handler_contract = zts.handler_contract;
const imports_mod = @import("precompile_imports.zig");
const ImportReader = imports_mod.ImportReader;
const collectImportedCalls = imports_mod.collectImportedCalls;

pub const PathAnalysis = struct {
    paths_enumerated: u32,
    paths_exhaustive: bool,
    behaviors_exhaustive: bool,
    /// Why coverage is or is not complete. A static string from
    /// `PathGenerator.Coverage.note`, so nothing owns it.
    paths_coverage_note: []const u8,
    max_io_depth: ?u32,
    cost_bounded: bool,
    cost_envelope: ?handler_contract.CostEnvelope,
    behaviors: std.ArrayList(handler_contract.BehaviorPath),
    fault_coverage: handler_contract.FaultCoverageInfo,
    fault_clean: bool,
    /// See `FaultStamp.cause`.
    fault_cause: ?handler_contract.PropertyCause,
    /// The cause's snippet when it was allocated (it names an imported file or a path).
    /// Whoever takes the cause for a contract moves this to the contract and
    /// sets it null; otherwise `deinit` frees it.
    fault_cause_snippet_owned: ?[]const u8 = null,
    /// The `authenticated` answer. False until `takeAuthentication` runs.
    authenticated: bool = false,
    /// Why `takeAuthentication` refused, or null.
    authentication_cause: ?handler_contract.PropertyCause = null,

    /// Read `authenticated` from the paths of `generator` and the verifier
    /// calls of the completed flow pass. The import scan runs only when the
    /// flow pass saw a verifier call, so other handlers do not pay for it.
    pub fn takeAuthentication(
        self: *PathAnalysis,
        allocator: std.mem.Allocator,
        generator: *zts.PathGenerator,
        handler_fn: ir.NodeIndex,
        flow: *const zts.FlowChecker,
        module_facts: *const zts.pipeline.ModuleFacts,
        handler_path: []const u8,
        import_reader: ?ImportReader,
    ) !void {
        const calls = flow.verifierCalls();
        var imported = if (calls.len > 0)
            try collectImportedCalls(allocator, .guarded, module_facts, handler_path, import_reader)
        else
            null;
        defer if (imported) |*scan| scan.deinit(allocator);
        const entries = if (imported) |scan| scan.entries.items else null;
        const refusal = try zts.authenticationRefusal(allocator, generator, handler_fn, calls, entries);
        self.authenticated = refusal == null;
        self.authentication_cause = if (refusal) |found| .{
            .line = found.line,
            .column = found.column,
            .snippet = found.reason.text(),
        } else null;
    }

    pub fn deinit(self: *PathAnalysis, allocator: std.mem.Allocator) void {
        if (self.fault_cause_snippet_owned) |snippet| allocator.free(snippet);
        if (self.cost_envelope) |*envelope| envelope.deinit(allocator);
        for (self.behaviors.items) |*behavior| behavior.deinit(allocator);
        self.behaviors.deinit(allocator);
    }

    /// Take the fault facts from a stamp. The snippet allocation moves here,
    /// so the stamp no longer frees it.
    pub fn takeFaultStamp(self: *PathAnalysis, stamp: *FaultStamp) void {
        self.fault_coverage = stamp.coverage;
        self.fault_clean = stamp.clean;
        self.fault_cause = stamp.cause;
        self.fault_cause_snippet_owned = stamp.cause_snippet_owned;
        stamp.cause_snippet_owned = null;
    }
};

/// The verifier facts that a driver stamps on the contract properties. Each
/// driver fills every field from its own verifier run; `false` means unproven.
pub const VerifierFacts = struct {
    state_isolated: bool,
    /// The verifier ran and found a write to state that later requests read.
    /// False when verification did not run, so an unverified build keeps its
    /// properties.
    shares_state: bool,
    result_safe: bool,
    optional_safe: bool,
    /// The write to module state that a driver chose, when it found one with a
    /// line. It names the cause of each property that `shares_state` removes.
    /// The cause borrows its file. `applyContractFacts` copies the file into
    /// `HandlerContract.owned_state_write_file`, so the borrowed file needs to
    /// outlive that call only.
    state_write: ?handler_contract.PropertyCause = null,
};

/// The facts a driver applies to a contract after its own analysis. A null
/// member leaves that part of the contract untouched, so a driver applies the
/// verifier facts first and the path facts after the passes that sit between.
pub const ContractFacts = struct {
    verifier: ?VerifierFacts = null,
    /// Moved into the contract: the cost envelope, the behaviors, and the
    /// fault cause snippet leave this value. The caller still calls `deinit`
    /// on it for anything not moved.
    paths: ?*PathAnalysis = null,
};

/// A handler whose response can depend on state that earlier requests wrote is
/// not deterministic, and one that writes shared state is not read-only,
/// retry-safe, pure, or stateless. The virtual-module effect row does not see a
/// write to module state, so the verifier fact clears these here.
fn clearSharedStateProperties(props: *handler_contract.HandlerProperties) void {
    props.pure = false;
    props.stateless = false;
    props.read_only = false;
    props.retry_safe = false;
    props.deterministic = false;
    props.idempotent = false;
}

/// Record the write that removed each shared-state property, so a ZTS500 can
/// name it. A property that was already false before the shared-state fact, or
/// that this fact left alone, is not recorded: another cause owns it.
fn recordStateWrite(
    allocator: std.mem.Allocator,
    contract: *handler_contract.HandlerContract,
    recorded: ?handler_contract.PropertyCause,
    before: handler_contract.HandlerProperties,
    after: handler_contract.HandlerProperties,
) void {
    const provenance = &contract.property_provenance;
    // The contract owns the file of the cause that it keeps, and frees the file
    // of the cause that it replaces.
    if (contract.owned_state_write_file) |old| allocator.free(old);
    contract.owned_state_write_file = if (recorded) |write| write.file else null;
    provenance.state_write = recorded;
    provenance.state_write_removed = .empty;
    if (recorded == null) return;
    // The verifier fact alone sets `state_isolated`, so the write is its cause
    // whatever the contract held before.
    if (!after.state_isolated) provenance.state_write_removed.insert(.state_isolated);
    if (before.pure and !after.pure) provenance.state_write_removed.insert(.pure);
    if (before.stateless and !after.stateless) provenance.state_write_removed.insert(.stateless);
    if (before.read_only and !after.read_only) provenance.state_write_removed.insert(.read_only);
    if (before.retry_safe and !after.retry_safe) provenance.state_write_removed.insert(.retry_safe);
    if (before.deterministic and !after.deterministic) provenance.state_write_removed.insert(.deterministic);
    if (before.idempotent and !after.idempotent) provenance.state_write_removed.insert(.idempotent);
}

/// The compiled modules of a graph, to find the file and the nodes of a flow
/// module id. Both borrow the graph, which outlives every cause that names a
/// path of it.
pub const GraphModules = struct {
    graph: *const zts.modules.ModuleGraph,
    compile_result: *const zts.modules.CompileResult,

    pub const Resolved = struct {
        /// Holds the path of the file, as the ZTS310 row of a write prints it.
        module: *const zts.modules.module_graph.Module,
        /// The nodes of the module, which a write of the module names.
        view: zts.IrView,
    };

    /// The module of a flow module id: 0 is the entry, and a dependency is its
    /// position in execution order plus one. Null for an id past the
    /// dependencies. The graph compile also stores the writes of the entry under
    /// the entry position plus one, and that id is past the dependencies.
    pub fn resolve(self: GraphModules, id: zts.pipeline.FlowModuleId) ?Resolved {
        const entry_position = self.graph.execution_order.len -| 1;
        const runtime_position: usize = if (id == 0) entry_position else id - 1;
        if (id != 0 and runtime_position >= entry_position) return null;
        const graph_index = self.graph.execution_order[runtime_position];
        const position = self.compile_result.positionOfModule(graph_index) orelse return null;
        const parser = &self.compile_result.parsers[position];
        return .{
            .module = &self.graph.module_list.items[graph_index],
            .view = zts.IrView.fromIRStore(&parser.nodes, &parser.constants),
        };
    }
};

/// The write to module state that names the cause of `shares_state`, or null
/// when no write has a line. A write in the entry is the cause when it exists:
/// an entry verifier finding in `verifier_diagnostics`, or a flow site of module
/// 0 in `flow_sites`, whichever comes first in source order. Without one, the
/// cause is the earliest write of the dependency that runs first, among the
/// dependency verifier findings in `dependency_verifier` and the flow sites. The
/// cause then borrows the path of that dependency. `modules` is null for a
/// compile of one file, which has no dependency.
pub fn firstWriteCause(
    entry_view: zts.IrView,
    verifier_diagnostics: []const zts.VerifierDiagnostic,
    flow_sites: []const WriteSite,
    dependency_verifier: []const WriteSite,
    modules: ?GraphModules,
) ?handler_contract.PropertyCause {
    var first: ?ir.NodeIndex = null;
    for (verifier_diagnostics) |diagnostic| {
        if (diagnostic.kind != .module_scope_mutation) continue;
        first = zts.spec_discharge.earlierWrite(entry_view, first, diagnostic.node);
    }
    for (flow_sites) |site| {
        if (site.module != 0) continue;
        first = zts.spec_discharge.earlierWrite(entry_view, first, site.node);
    }
    if (first) |node| {
        const loc = entry_view.getLoc(node) orelse return null;
        return .{ .line = loc.line, .column = loc.column, .snippet = handler_contract.state_write_snippet };
    }
    const graph = modules orelse return null;
    var chosen: ?GraphModules.Resolved = null;
    var chosen_id: zts.pipeline.FlowModuleId = 0;
    var earliest: ?ir.NodeIndex = null;
    const lists = [_][]const WriteSite{ dependency_verifier, flow_sites };
    for (lists) |list| {
        for (list) |site| {
            if (site.module == 0) continue;
            const resolved = graph.resolve(site.module) orelse continue;
            if (resolved.view.getLoc(site.node) == null) continue;
            if (chosen != null and site.module > chosen_id) continue;
            if (chosen == null or site.module < chosen_id) {
                chosen = resolved;
                chosen_id = site.module;
                earliest = null;
            }
            earliest = zts.spec_discharge.earlierWrite(resolved.view, earliest, site.node);
        }
    }
    const found = chosen orelse return null;
    const loc = found.view.getLoc(earliest orelse return null) orelse return null;
    return .{
        .line = loc.line,
        .column = loc.column,
        .snippet = handler_contract.state_write_snippet,
        .file = found.module.path,
    };
}

/// A write that a request makes to state that outlives it, named by the flow
/// module that holds it and the node of the assignment or call.
pub const WriteSite = struct {
    module: zts.pipeline.FlowModuleId,
    node: ir.NodeIndex,
};

/// The flow half of the shared-state fact. The evaluator followed the handler
/// and a request wrote persistent state, or it could not follow the handler,
/// which proves nothing about state. Every writer of `shares_state` joins this
/// with the verifier fact, so there is one rule and no copy of it.
pub fn flowSharesState(flow: *const zts.FlowChecker) bool {
    return flow.cleared() or flow.persistentWrites().len > 0;
}

const flow_write_message = "a request writes state that outlives it (breaks cross-request isolation)";

const flow_write_help = "copy the value into a local before the write, or move the state to zttp:cache";

/// The ZTS310 warning for a write that the flow evaluator found and the
/// verifier did not name. It points at the write, in the module that holds it.
pub fn flowWriteDiagnostic(site: WriteSite) zts.VerifierDiagnostic {
    return .{
        .severity = .warning,
        .kind = .module_scope_mutation,
        .node = site.node,
        .message = flow_write_message,
        .help = flow_write_help,
    };
}

/// The persistent writes of `flow` that no ZTS310 finding of the verifier names,
/// each site once. `entry_verifier` is the verifier output of the entry module
/// (flow module 0), and `dependency_reported` lists the verifier findings of
/// the dependency modules. The caller frees the slice.
pub fn unreportedWrites(
    allocator: std.mem.Allocator,
    flow: *const zts.FlowChecker,
    entry_verifier: []const zts.VerifierDiagnostic,
    dependency_reported: []const WriteSite,
) ![]WriteSite {
    var sites: std.ArrayList(WriteSite) = .empty;
    errdefer sites.deinit(allocator);
    next_write: for (flow.persistentWrites()) |write| {
        if (write.module == 0) {
            for (entry_verifier) |diagnostic| {
                if (diagnostic.kind == .module_scope_mutation and diagnostic.node == write.node) continue :next_write;
            }
        }
        for (dependency_reported) |reported| {
            if (reported.module == write.module and reported.node == write.node) continue :next_write;
        }
        for (sites.items) |seen| {
            if (seen.module == write.module and seen.node == write.node) continue :next_write;
        }
        try sites.append(allocator, .{ .module = write.module, .node = write.node });
    }
    return sites.toOwnedSlice(allocator);
}

/// The one writer of the verifier, path, and fault facts on a contract. Both
/// drivers (`compileHandler` and `runCheckOnParsedSource`) fill a
/// `ContractFacts` from their own analysis and call this, so a new contract
/// fact is added here once. The one allocation, the copy of the file of the
/// state-write cause, happens before the first change, so a failed copy leaves
/// the contract as it was.
pub fn applyContractFacts(
    allocator: std.mem.Allocator,
    contract: *handler_contract.HandlerContract,
    facts: ContractFacts,
) !void {
    if (facts.verifier) |verifier| {
        if (contract.properties) |*props| {
            // The verifier borrows the file of its cause. The contract keeps a copy.
            const recorded: ?handler_contract.PropertyCause = if (verifier.shares_state)
                (if (verifier.state_write) |write| try write.cloneOwned(allocator) else null)
            else
                null;
            const before = props.*;
            props.state_isolated = verifier.state_isolated;
            if (verifier.shares_state) clearSharedStateProperties(props);
            props.result_safe = verifier.result_safe;
            props.optional_safe = verifier.optional_safe;
            recordStateWrite(allocator, contract, recorded, before, props.*);
        }
    }
    if (facts.paths) |paths| {
        if (contract.properties) |*props| {
            props.max_io_depth = paths.max_io_depth;
            props.cost_bounded = paths.cost_bounded;
            props.fault_covered = paths.fault_clean;
            props.authenticated = paths.authenticated;
        }
        contract.property_provenance.authenticated = paths.authentication_cause;
        contract.property_provenance.fault_covered = paths.fault_cause;
        // The cause borrows its snippet, so the contract takes the
        // allocation that backs it.
        if (contract.owned_fault_cause_snippet) |old| allocator.free(old);
        contract.owned_fault_cause_snippet = paths.fault_cause_snippet_owned;
        paths.fault_cause_snippet_owned = null;
        if (paths.cost_envelope) |envelope| {
            contract.cost_envelope = envelope;
            paths.cost_envelope = null;
        }
        contract.behaviors = paths.behaviors;
        paths.behaviors = .empty;
        contract.behaviors_exhaustive = paths.behaviors_exhaustive;
        contract.fault_coverage = paths.fault_coverage;
    }
}

/// Enumerate the paths of `handler_fn`, and read the fault coverage and the
/// `authenticated` answer from them. The files that the handler imports decide
/// both. Caller owns the result.
pub fn analyzeHandlerPaths(
    state_allocator: std.mem.Allocator,
    output_allocator: std.mem.Allocator,
    ir_view: zts.IrView,
    atoms: *zts.AtomTable,
    module_facts: *const zts.pipeline.ModuleFacts,
    analysis_session: *zts.pipeline.ModuleAnalysisSession,
    handler_fn: ir.NodeIndex,
    handler_path: []const u8,
    include_behaviors: bool,
    import_reader: ?ImportReader,
) !PathAnalysis {
    // Fault coverage reads every file the handler imports, because a failable
    // call there is on no path of this handler. A null scan (no filesystem)
    // leaves each such import counted as unseen.
    var imported = try collectImportedCalls(state_allocator, .failable, module_facts, handler_path, import_reader);
    defer if (imported) |*scan| scan.deinit(state_allocator);
    const path_effects = try analysis_session.pathEffectFacts();
    var generator = zts.PathGenerator.init(state_allocator, ir_view, atoms, path_effects);
    defer generator.deinit();
    // The CHECK analysis owner keeps these facts alive through path cleanup.
    generator.facts.borrowed = module_facts;
    generator.setImportedScan(if (imported) |scan| scan.entries.items else null);
    try generator.generate(handler_fn);

    var analysis = try summarizeGeneratedPaths(output_allocator, &generator, include_behaviors);
    errdefer analysis.deinit(output_allocator);
    const tests = generator.getTests();

    var checker = zts.FaultCoverageChecker.init(output_allocator, tests);
    defer checker.deinit();
    try checker.analyze();
    var stamp = try stampFaultCoverage(output_allocator, ir_view, &generator, &checker);
    analysis.takeFaultStamp(&stamp);
    const flow = try analysis_session.completedFlow();
    try analysis.takeAuthentication(state_allocator, &generator, handler_fn, flow, module_facts, handler_path, import_reader);
    return analysis;
}

/// The fault coverage facts of one generated path set: the record the contract
/// carries, the `fault_covered` property bit, and the cause of the first unseen
/// call. The check path and the compile path both take them from here, so the
/// record, the property, and the cause cannot disagree between the two.
const FaultStamp = struct {
    coverage: handler_contract.FaultCoverageInfo,
    clean: bool,
    /// Where the first unseen failable call sits. With no unseen call, the first
    /// response that can be a success after a critical call failed. The snippet
    /// is the export name (a static string from the module binding) or the
    /// allocation in `cause_snippet_owned`.
    cause: ?handler_contract.PropertyCause,
    /// The cause's snippet when it was allocated (it names an imported file or a path).
    /// Whoever takes the cause moves it and sets this null; otherwise the
    /// caller frees it.
    cause_snippet_owned: ?[]const u8,

    pub fn deinit(self: *FaultStamp, allocator: std.mem.Allocator) void {
        if (self.cause_snippet_owned) |snippet| allocator.free(snippet);
        self.cause_snippet_owned = null;
    }
};

/// Read the fault facts from a generator and a checker that already ran
/// `analyze` over the generator's tests.
pub fn stampFaultCoverage(
    output_allocator: std.mem.Allocator,
    ir_view: zts.IrView,
    generator: *zts.PathGenerator,
    checker: *const zts.FaultCoverageChecker,
) !FaultStamp {
    const report = checker.getReport();
    const unseen = generator.unseenFailableCalls();
    const analysis_complete = generator.faultAnalysisComplete();
    var stamp = FaultStamp{
        .coverage = .{
            .total_failable = report.total_failable,
            .covered = report.covered,
            .warnings = report.warning_count,
            .unseen_calls = @intCast(unseen.len),
            .upstream_fallback_sites = report.upstream_fallback_sites,
            .analysis_complete = analysis_complete,
        },
        .clean = report.isClean() and analysis_complete,
        .cause = null,
        .cause_snippet_owned = null,
    };
    if (unseen.len > 0) {
        const loc = ir_view.getLoc(unseen[0].node);
        const described = try unseen[0].describe(output_allocator);
        if (described.owned) stamp.cause_snippet_owned = described.text;
        stamp.cause = .{
            .line = if (loc) |l| l.line else 0,
            .column = if (loc) |l| l.column else 0,
            .snippet = described.text,
        };
    } else for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity != .warning) continue;
        const loc = ir_view.getLoc(diagnostic.exit);
        const answer = switch (diagnostic.status) {
            .known => "a success",
            .unknown => "a status that the analysis cannot read",
        };
        const text = try output_allocator.print(
            handler_contract.fault_path_snippet_start ++ "{s}, and {s} can have failed",
            .{ answer, diagnostic.func_name },
        );
        stamp.cause_snippet_owned = text;
        stamp.cause = .{
            .line = if (loc) |l| l.line else 0,
            .column = if (loc) |l| l.column else 0,
            .snippet = text,
        };
        break;
    }
    return stamp;
}

/// Summarize paths already generated by the caller. Fault analysis stays local.
pub fn summarizeGeneratedPaths(
    output_allocator: std.mem.Allocator,
    generator: *zts.PathGenerator,
    include_behaviors: bool,
) !PathAnalysis {
    const tests = generator.getTests();
    var analysis = PathAnalysis{
        .paths_enumerated = @intCast(tests.len),
        // Ask the generator rather than recomputing the MAX_PATHS comparison:
        // it also knows whether anything was summarized instead of enumerated.
        .paths_exhaustive = generator.pathsExhaustive(),
        .behaviors_exhaustive = generator.pathsExhaustive() and generator.getHandlerTests().len == tests.len,
        .paths_coverage_note = generator.coverage().note(),
        .max_io_depth = null,
        .cost_bounded = false,
        .cost_envelope = null,
        .behaviors = .empty,
        .fault_coverage = .{ .total_failable = 0, .covered = 0, .warnings = 0, .analysis_complete = false },
        .fault_clean = false,
        .fault_cause = null,
    };
    errdefer analysis.deinit(output_allocator);

    if (tests.len > 0) {
        analysis.cost_envelope = try generator.buildCostEnvelope(output_allocator);
        analysis.max_io_depth = switch (analysis.cost_envelope.?.total) {
            .constant => |count| count,
            // exhaustive: .linear and .unbounded have no fixed I/O depth, so the report leaves it null.
            else => null,
        };
        // Not conjoined with `exhaustive`: a summarized loop loses path
        // coverage but keeps its symbolic cost bound, and truncation already
        // forces the total to unbounded, so the class test alone covers it.
        analysis.cost_bounded = analysis.cost_envelope.?.total.class() != .unbounded;
    }
    if (include_behaviors) {
        analysis.behaviors = try generator.toBehaviorPaths(output_allocator);
    }

    return analysis;
}
