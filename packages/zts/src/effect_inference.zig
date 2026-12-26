//! Effect-row inference for user-defined functions.
//!
//! Extends the proof boundary across the call graph. Every named function
//! gets an `EffectRow` recording the union of capabilities required by its
//! direct or transitive calls, plus determinism, purity, and recursion.
//!
//! Algorithm: bottom-up fixed-point over a per-function direct-effect base.
//! Each function's base row captures local facts (Date.now, fetchSync, calls
//! to imported module functions). Propagation iterates user-function calls
//! until rows stabilise. Recursion is detected by a final DFS over the
//! callee map; functions reachable from themselves are flagged.

const std = @import("std");
const ir = @import("zts-engine").parser.ir;
const object = @import("zts-engine").object;
const atom_table = @import("zts-engine").atom_table;
const diagnostic_catalog = @import("diagnostic_catalog.zig");
const module_binding = @import("zts-engine").module_binding;
const builtin_modules = @import("zts-engine").builtin_modules;
const manifest_registry_mod = @import("manifest_registry.zig");
const module_facts_mod = @import("module_facts.zig");
const intrinsic_lowering = @import("intrinsic_lowering.zig");
const route_resolution = @import("route_resolution.zig");
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");
const packBindingKey = @import("binding_key.zig").packBindingKey;
const known_globals = @import("zts-base").known_globals;

const NodeIndex = ir.NodeIndex;
const IrView = ir.IrView;
const null_node = ir.null_node;
const Capability = module_binding.ModuleCapability;

pub const CapabilitySet = std.EnumSet(Capability);

/// A callee that reads the clock, draws randomness, reaches the network, or
/// reads stored data can return a different value on the next run, so its
/// caller is not deterministic. `module_binding.capabilityVaries` classifies
/// each capability.
fn reachesVaryingSource(caps: CapabilitySet) bool {
    var it = caps.iterator();
    while (it.next()) |cap| {
        if (module_binding.capabilityVaries(cap)) return true;
    }
    return false;
}

/// Whether a built-in export returns a value that differs between runs, by
/// the binding rule that the flow analysis also reads. An export of a module
/// that is not built in answers false here; its capability set is charged
/// through `reachesVaryingSource`, and an unknown module gets every capability.
fn importExportVaries(module: []const u8, name: []const u8) bool {
    const found = builtin_modules.findExport(module, name) orelse return false;
    return module_binding.exportVaries(found.binding, found.func);
}

pub const EffectRow = struct {
    capabilities: CapabilitySet = CapabilitySet.empty,
    deterministic: bool = true,
    pure: bool = true,
    recursive: bool = false,
    has_egress: bool = false,
    /// True when a direct or transitive call reads mutable cache state.
    cache_reads: bool = false,
    /// True when a direct or transitive call reaches an imported module export
    /// classified `.write`. Drives the per-function `read_only` capsule
    /// property: `read_only == !writes and !has_egress`.
    writes: bool = false,
    /// True when the function calls through a value this could not resolve to
    /// an import or a user function - a function-typed parameter, a local
    /// holding a function, or an unknown global. The row is then a LOWER
    /// bound: what the callee reaches is unknown and absent from every field
    /// above. Nothing may read this row as an over-approximation, which is
    /// what a ceiling check, a budget check, and every capsule property need.
    lower_bound: bool = false,
    /// True when a function value in this function's module, or in a sibling
    /// module it reaches, sits outside the closed positions that
    /// `scanFunctionValueEscapes` lists. The call graph is then not complete:
    /// a call through that value has no edge, so a recursion through it leaves
    /// no cycle for `detectRecursion`. This refuses `total` and `cost_bounded`
    /// and nothing else. It is a field of its own and not `lower_bound`, which
    /// would also refuse the `Effects` ceiling (ZTS512).
    function_value_escape: bool = false,
    /// True when a function this row describes reaches an assignment or
    /// mutation of module state that the verifier named, in this module or in
    /// a module it imports. No `EffectRow` field sees such a write otherwise:
    /// the assignment visitor reads the operands only. It stays clear on a
    /// function's own row for a write in its own module; the export rows and
    /// the imported rows carry it across a file boundary. `read_only` capsule
    /// discharge reads it as a state writer.
    writes_module_state: bool = false,

    pub const empty: EffectRow = .{};

    pub fn merge(a: EffectRow, b: EffectRow) EffectRow {
        return .{
            .capabilities = a.capabilities.unionWith(b.capabilities),
            .deterministic = a.deterministic and b.deterministic,
            .pure = a.pure and b.pure,
            .recursive = a.recursive or b.recursive,
            .has_egress = a.has_egress or b.has_egress,
            .cache_reads = a.cache_reads or b.cache_reads,
            .writes = a.writes or b.writes,
            .lower_bound = a.lower_bound or b.lower_bound,
            .function_value_escape = a.function_value_escape or b.function_value_escape,
            .writes_module_state = a.writes_module_state or b.writes_module_state,
        };
    }

    pub fn eql(a: EffectRow, b: EffectRow) bool {
        return a.capabilities.eql(b.capabilities) and
            a.deterministic == b.deterministic and
            a.pure == b.pure and
            a.recursive == b.recursive and
            a.has_egress == b.has_egress and
            a.cache_reads == b.cache_reads and
            a.writes == b.writes and
            a.lower_bound == b.lower_bound and
            a.function_value_escape == b.function_value_escape and
            a.writes_module_state == b.writes_module_state;
    }

    /// `read_only` capsule property: the function performs no external writes
    /// and opens no egress. Derived, not stored, so it always tracks the
    /// other fields.
    pub fn readOnly(self: EffectRow) bool {
        return !self.writes and !self.has_egress;
    }
};

/// The first function value in a module that sits outside the closed
/// positions `scanFunctionValueEscapes` accepts. `name` is borrowed from the
/// atom table or a static string while an `Analyzer` holds it, and owned by an
/// `EffectFacts` once projected.
pub const FunctionValueEscape = struct {
    line: u32,
    column: u32,
    name: []const u8,
    /// `value`: the site itself sits outside every closed position.
    /// `sibling`: the site is a closed reference to a relative import whose
    /// module lets a function value escape, or whose result is unknown.
    cause: Cause = .value,

    pub const Cause = enum { value, sibling };

    /// The clause a refusal puts after the site, so the author sees why it
    /// escapes. A sibling import is only called, not used as a value.
    pub fn reason(self: FunctionValueEscape) []const u8 {
        return switch (self.cause) {
            .value => "is used as a value",
            .sibling => "is imported from a module where a function value escapes or whose effects are unknown",
        };
    }
};

/// A visible export's completed effect result.
///
/// `callable` covers named functions, arrows, aliases, and function holders.
/// `data` covers only values whose initializer proves that they cannot hold a
/// function. `blocked` covers missing exports and unresolved value shapes.
pub const ExportEffect = union(enum) {
    callable: EffectRow,
    data: EffectRow,
    blocked,
};

/// An imported result keyed by the local import slot in the consuming module.
pub const ImportedEffect = struct {
    slot: u16,
    effect: ExportEffect,
};

const ExportEffectEntry = struct {
    name: []const u8,
    effect: ExportEffect,
};

/// An owned table of visible export results.
pub const ExportEffects = struct {
    entries: []const ExportEffectEntry = &.{},

    /// Return the named result. An absent name is a blocked result.
    pub fn lookup(self: *const ExportEffects, name: []const u8) ExportEffect {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.effect;
        }
        return .blocked;
    }

    pub fn clone(self: *const ExportEffects, allocator: std.mem.Allocator) !ExportEffects {
        if (self.entries.len == 0) return .{};
        const entries = try allocator.alloc(ExportEffectEntry, self.entries.len);
        var copied: usize = 0;
        errdefer {
            for (entries[0..copied]) |entry| allocator.free(entry.name);
            allocator.free(entries);
        }
        for (self.entries, 0..) |entry, index| {
            entries[index] = .{
                .name = try allocator.dupe(u8, entry.name),
                .effect = entry.effect,
            };
            copied += 1;
        }
        return .{ .entries = entries };
    }

    pub fn deinit(self: *ExportEffects, allocator: std.mem.Allocator) void {
        for (self.entries) |entry| allocator.free(entry.name);
        if (self.entries.len > 0) allocator.free(self.entries);
        self.* = .{};
    }
};

/// The import through which a function first reached a writer of module state
/// in another file. Borrowed from the module facts while an `Analyzer` holds
/// it, and owned by an `EffectFacts` once projected.
pub const ImportedWriter = struct {
    module: []const u8,
    name: []const u8,
};

pub const FunctionEffect = struct {
    name: []const u8,
    binding_key: u32,
    decl_node: NodeIndex,
    body_node: NodeIndex,
    row: EffectRow = .{},
    /// Capabilities reached by this function's own direct module calls,
    /// captured before call-graph propagation. `row.capabilities` is the
    /// transitive union; `direct_caps` is the subset this function reaches
    /// itself, used to attribute a budget violation (ZTS607) to the helper
    /// that actually performs the call rather than every caller above it.
    direct_caps: CapabilitySet = CapabilitySet.empty,
    /// True when the function declaration sits under an `export`. The
    /// opt-in docs mode asks exported helpers to carry explicit capsules.
    exported: bool = false,
    /// The first import, in walk order, whose supplied row carried
    /// `writes_module_state`. A function that reaches a writer only through a
    /// local function leaves it null. A repair message reads it; no verdict
    /// does.
    imported_writer: ?ImportedWriter = null,
};

/// Configuration for one immutable effect-fact projection.
///
/// Every pointer is borrowed only while `buildEffectFacts` runs. The returned
/// facts own all data that their query methods expose.
pub const EffectFactsOptions = struct {
    pub const ContractProjection = union(enum) {
        unrequested,
        complete: struct {
            selected_handler: ?NodeIndex,
        },
    };

    manifest_registry: ?*const manifest_registry_mod.Registry = null,
    module_facts: ?*const module_facts_mod.ModuleFacts = null,
    type_source: ?type_env_mod.ConsumerTypeSource = null,
    imported_effects: []const ImportedEffect = &.{},
    /// Nodes of the module-state writes that the verifier named in this
    /// module. A function export whose body, or a callee's or referenced
    /// function's body, holds one gets `writes_module_state` on its export row;
    /// so does a holder export whose initializer holds one. Empty when no
    /// verifier ran. Borrowed only while `buildEffectFacts` runs.
    state_write_nodes: []const NodeIndex = &.{},
    /// The exports of this module whose checked type can hold no function
    /// (`ExportedSignatures.dataExports`). Such an export is data for each
    /// initializer. Without this list, only the shape of an initializer proves
    /// that. Borrowed only while `buildEffectFacts` runs.
    data_exports: []const []const u8 = &.{},
    contract_projection: ContractProjection = .unrequested,
};

pub const ContractEffectSummary = struct {
    has_any_call: bool = false,
    io: module_binding.EffectClass = .none,
    has_cache_read: bool = false,
    has_egress: bool = false,
    unknown: bool = false,

    fn includeCall(self: *ContractEffectSummary, effect: module_binding.EffectClass) void {
        switch (effect) {
            .write => self.io = .write,
            .read => if (self.io == .none) {
                self.io = .read;
            },
            .none => {},
        }
    }

    pub fn includeEgress(self: *ContractEffectSummary) void {
        self.has_egress = true;
        self.has_any_call = true;
        self.io = .write;
    }
};

pub const ContractEffectFacts = struct {
    summary: ContractEffectSummary,
    selected_handler: ?NodeIndex,
    first_handler_index: ?usize,
    handler_reachable: []const bool = &.{},

    fn deinit(self: *ContractEffectFacts, allocator: std.mem.Allocator) void {
        if (self.handler_reachable.len > 0) allocator.free(self.handler_reachable);
        self.* = undefined;
    }
};

pub const ContractEffectProjection = union(enum) {
    unrequested,
    complete: ContractEffectFacts,
};

/// One completed, immutable effect analysis.
///
/// The projection owns function names, both edge stores, export results, and
/// recursion reachability. It borrows no analyzer, parser, atom, or scratch
/// storage. Query methods allocate nothing.
pub const EffectFacts = struct {
    functions: []const FunctionEffect = &.{},
    callee_starts: []const u32 = &.{},
    callee_storage: []const usize = &.{},
    value_starts: []const u32 = &.{},
    value_storage: []const usize = &.{},
    export_effects: ExportEffects = .{},
    reaches_recursion: []const bool = &.{},
    /// The first function value of this module outside the closed positions,
    /// or null. `name` is owned. Every function row carries the flag too; this
    /// holds the site a diagnostic names.
    function_value_escape: ?FunctionValueEscape = null,
    contract: ContractEffectProjection = .unrequested,

    pub fn deinit(self: *EffectFacts, allocator: std.mem.Allocator) void {
        for (self.functions) |function| {
            allocator.free(function.name);
            if (function.imported_writer) |writer| {
                allocator.free(writer.module);
                allocator.free(writer.name);
            }
        }
        if (self.functions.len > 0) allocator.free(self.functions);
        if (self.callee_starts.len > 0) allocator.free(self.callee_starts);
        if (self.callee_storage.len > 0) allocator.free(self.callee_storage);
        if (self.value_starts.len > 0) allocator.free(self.value_starts);
        if (self.value_storage.len > 0) allocator.free(self.value_storage);
        self.export_effects.deinit(allocator);
        if (self.reaches_recursion.len > 0) allocator.free(self.reaches_recursion);
        if (self.function_value_escape) |site| allocator.free(site.name);
        switch (self.contract) {
            .unrequested => {},
            .complete => |*contract| contract.deinit(allocator),
        }
        self.* = .{};
    }

    pub fn lookup(self: *const EffectFacts, name: []const u8) ?EffectRow {
        for (self.functions) |function| {
            if (std.mem.eql(u8, function.name, name)) return function.row;
        }
        return null;
    }

    pub fn all(self: *const EffectFacts) []const FunctionEffect {
        return self.functions;
    }

    pub fn calleesOf(self: *const EffectFacts, function_index: usize) []const usize {
        const start = self.callee_starts[function_index];
        const end = self.callee_starts[function_index + 1];
        return self.callee_storage[start..end];
    }

    pub fn valueRefsOf(self: *const EffectFacts, function_index: usize) []const usize {
        const start = self.value_starts[function_index];
        const end = self.value_starts[function_index + 1];
        return self.value_storage[start..end];
    }

    /// Return false when `body_node` does not name a projected function.
    pub fn reachesRecursion(self: *const EffectFacts, body_node: NodeIndex) bool {
        for (self.functions, 0..) |function, index| {
            if (function.body_node == body_node) return self.reaches_recursion[index];
        }
        return false;
    }

    /// The propagated row of the function whose body is `body_node`, or null
    /// when no projected function has that body.
    pub fn rowOfBody(self: *const EffectFacts, body_node: NodeIndex) ?EffectRow {
        for (self.functions) |function| {
            if (function.body_node == body_node) return function.row;
        }
        return null;
    }

    /// The first function value of the module that escapes the closed
    /// positions, or null. A termination claim over this module is unprovable
    /// while it is set: a call through the value has no call-graph edge.
    pub fn functionValueEscape(self: *const EffectFacts) ?FunctionValueEscape {
        return self.function_value_escape;
    }

    pub fn requireContract(self: *const EffectFacts) !*const ContractEffectFacts {
        return switch (self.contract) {
            .unrequested => error.ContractProjectionUnrequested,
            .complete => |*contract| contract,
        };
    }
};

/// Path consumers receive either a complete immutable projection or an
/// explicit conservative outcome.
pub const EffectFactsRef = union(enum) {
    complete: *const EffectFacts,
    unavailable,
};

const ImportedFunction = struct {
    slot: u16,
    module: []const u8,
    name: []const u8,
};

/// The `owner` passed to the walk while a module-level initializer is being
/// walked. It equals no function index, so no edge is mistaken for
/// self-recursion and no parameter type is looked up.
const module_scope_owner: usize = std.math.maxInt(usize);

/// A module-level binding that may hold function values. Its `row` and
/// `users` are what a reference to it charges: the row is the effects of the
/// imports and closures in its initializer, and `users` is every user
/// function that initializer calls or holds. `refs` names the other module
/// bindings it mentions, resolved to a fixed point so an alias of an alias
/// carries the whole set.
const ModuleBinding = struct {
    key: u32,
    name: ?[]const u8,
    init_node: NodeIndex,
    exported: bool = false,
    row: EffectRow = .{},
    users: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    refs: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    /// Module bindings this initializer makes a member call through
    /// (`other.f()`). Whether that is a lower bound depends on whether
    /// `other` holds a function, which is only known after the closure.
    rooted_calls: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    /// True when the initializer, or a binding it mentions, holds a function
    /// value. A plain data object stays false and charges nothing.
    holds: bool = false,
    /// The initializer has a value-only shape. Alias dependencies must also
    /// prove data before `safe_data` becomes true.
    data_candidate: bool = false,
    safe_data: bool = false,
    /// The initializer contains an imported value whose result was blocked.
    blocked_value: bool = false,

    fn deinit(self: *ModuleBinding, allocator: std.mem.Allocator) void {
        self.users.deinit(allocator);
        self.refs.deinit(allocator);
        self.rooted_calls.deinit(allocator);
    }
};

const fetch_module_specifier: []const u8 = "zttp:fetch";
const fetch_export: []const u8 = "fetch";
const fetch_with_retry_export: []const u8 = "fetchWithRetry";
const fetch_sync_export: []const u8 = "fetchSync";
const cache_module_specifier: []const u8 = "zttp:cache";
const cache_get_export: []const u8 = "cacheGet";

fn isFetchExport(module: []const u8, name: []const u8) bool {
    if (!std.mem.eql(u8, module, fetch_module_specifier)) return false;
    return std.mem.eql(u8, name, fetch_export) or
        std.mem.eql(u8, name, fetch_with_retry_export) or
        std.mem.eql(u8, name, fetch_sync_export);
}

fn exportRequiresNetwork(binding: *const module_binding.ModuleBinding, exported: module_binding.FunctionBinding) bool {
    const caps = exported.required_capabilities orelse binding.required_capabilities;
    for (caps) |cap| {
        if (cap == .network) return true;
    }
    return false;
}

/// Maximum fixed-point iterations. A single iteration propagates each user
/// call's current row into its caller. Convergence is bounded by the
/// longest acyclic chain plus one; in practice handlers rarely exceed
/// three or four hops, so 16 is a generous safety net.
const max_iterations: u8 = 16;

pub const Analyzer = struct {
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    manifest_registry: ?*const manifest_registry_mod.Registry,
    functions: std.ArrayListUnmanaged(FunctionEffect),
    /// Completed sibling results keyed by this module's local import slot.
    /// Borrowed; the caller must keep the slice alive through `analyze`.
    imported_effects: []const ImportedEffect = &.{},
    /// See `EffectFactsOptions.data_exports`.
    data_exports: []const []const u8 = &.{},
    /// Shared import index, injected by the orchestrator when one exists for
    /// this compile. Borrowed; it must outlive the analyzer. When null the
    /// analyzer builds `owned_facts` for itself, which is what the in-file
    /// tests and any un-migrated caller do.
    facts: ?*const module_facts_mod.ModuleFacts = null,
    owned_facts: ?module_facts_mod.ModuleFacts = null,
    /// Type environment for reading a function-typed parameter's declared
    /// ceiling. Borrowed and optional: without it a call through a parameter
    /// stays a lower bound, which is the conservative answer this had before
    /// the type env was available at all.
    type_env: ?*const type_env_mod.TypeEnv = null,
    type_source: ?type_env_mod.ConsumerTypeSource = null,
    /// Map binding slot to index into `functions`. Used to resolve identifier
    /// callees back to a user-defined function.
    user_fn_by_slot: std.AutoHashMapUnmanaged(u16, usize),
    /// CSR-encoded direct callees per function: callee_starts[i..i+1] selects
    /// a slice of callee_storage holding the callees of function i. Has
    /// `fn_count + 1` entries with a trailing sentinel.
    callee_starts: std.ArrayListUnmanaged(u32),
    callee_storage: std.ArrayListUnmanaged(usize),
    /// CSR-encoded function-value references per function, beside the call
    /// edges. A reference to a function is not a call: `const t = [b]` makes
    /// `b` reachable and charges its row to the owner, but it must not make the
    /// owner recursive when `b` refers back. `propagate` and the reachability
    /// walks read both stores; `detectRecursion` and `reachesRecursion` read
    /// `callee_*` only.
    value_starts: std.ArrayListUnmanaged(u32),
    value_storage: std.ArrayListUnmanaged(usize),
    /// Functions already recorded as value references of the function being
    /// walked. Cleared per function.
    seen_values: std.AutoHashMapUnmanaged(usize, void),
    /// Module-level bindings whose initializer is not itself a function: an
    /// object or array of functions, an alias of an import, an alias of
    /// another such binding. One row and one function set per binding, built
    /// by `computeModuleBindings` before any function body is walked.
    module_bindings: std.ArrayListUnmanaged(ModuleBinding),
    /// `packBindingKey` of a declaration -> index in
    /// `module_bindings`.
    module_by_key: std.AutoHashMapUnmanaged(u32, usize),
    /// Set while the module-scope pass walks one initializer. Edges and
    /// module references found then belong to that binding, not to a
    /// function's CSR rows.
    module_acc: ?*ModuleBinding = null,
    /// Counts function values the walk has met: an import, a user function,
    /// a function-holding module binding, or a closure created in place. A
    /// caller reads the difference across a subtree to learn whether that
    /// subtree created or referenced one. A function in a callback slot is not
    /// counted, because the result of the call cannot hold it.
    fn_value_count: u32 = 0,
    /// The function values that a builtin calls during the call and neither
    /// returns nor keeps: positions P2, P2b, and P4 of
    /// `scanFunctionValueEscapes`, which fills this set. It is empty while the
    /// module pass runs, so a module binding counts every function value.
    callback_slots: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty,
    /// Name atoms of body-local bindings whose initializer created or
    /// referenced a function value (`const o = { f: w }`). A member call on
    /// such a binding is a lower bound. Keyed by name, not slot, because a
    /// closure sees the binding as an upvalue with a different slot; a name
    /// reused for an unrelated local only makes the answer more conservative.
    /// Cleared per function and per module initializer.
    holding_names: std.AutoHashMapUnmanaged(u16, void),
    /// The call node whose result the enclosing statement throws away, or
    /// `null_node`. Set only for the outermost call of an `expr_stmt`, so a
    /// nested call inside that statement is not mistaken for a discarded one.
    discarded_call: NodeIndex = null_node,
    /// Inline route functions currently being folded into an owner's row.
    /// Named routes use the ordinary call graph recursion machinery.
    inline_route_stack: std.AutoHashMapUnmanaged(NodeIndex, void),
    /// The first function value outside the closed positions, set by
    /// `scanFunctionValueEscapes`. Null when every function value in the
    /// module is in a position the call graph already covers.
    function_value_escape: ?FunctionValueEscape = null,

    pub fn init(allocator: std.mem.Allocator, ir_view: IrView, atoms: ?*atom_table.AtomTable) Analyzer {
        return initWithManifestRegistry(allocator, ir_view, atoms, null);
    }

    pub fn initWithManifestRegistry(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*atom_table.AtomTable,
        manifest_registry: ?*const manifest_registry_mod.Registry,
    ) Analyzer {
        return .{
            .allocator = allocator,
            .ir_view = ir_view,
            .atoms = atoms,
            .manifest_registry = manifest_registry,
            .functions = .empty,
            .user_fn_by_slot = .empty,
            .callee_starts = .empty,
            .callee_storage = .empty,
            .value_starts = .empty,
            .value_storage = .empty,
            .seen_values = .empty,
            .module_bindings = .empty,
            .module_by_key = .empty,
            .holding_names = .empty,
            .inline_route_stack = .empty,
        };
    }

    pub fn deinit(self: *Analyzer) void {
        if (self.owned_facts) |*owned| owned.deinit();
        self.functions.deinit(self.allocator);
        self.user_fn_by_slot.deinit(self.allocator);
        self.callee_starts.deinit(self.allocator);
        self.callee_storage.deinit(self.allocator);
        self.value_starts.deinit(self.allocator);
        self.value_storage.deinit(self.allocator);
        self.seen_values.deinit(self.allocator);
        for (self.module_bindings.items) |*mb| mb.deinit(self.allocator);
        self.module_bindings.deinit(self.allocator);
        self.module_by_key.deinit(self.allocator);
        self.holding_names.deinit(self.allocator);
        self.callback_slots.deinit(self.allocator);
        self.inline_route_stack.deinit(self.allocator);
    }

    pub fn analyze(self: *Analyzer, root: NodeIndex) !void {
        const source = self.type_source orelse type_env_mod.ConsumerTypeSource.omitted;
        const original_env = self.type_env;
        self.type_env = try source.validate();
        defer self.type_env = original_env;
        _ = try self.resolveFacts();
        try self.collectFunctions(root);
        try self.computeModuleBindings(root);
        try self.scanFunctionValueEscapes();
        try self.computeBaseEffects();
        try self.propagate();
        try self.detectRecursion();
    }

    pub fn lookup(self: *const Analyzer, name: []const u8) ?EffectRow {
        for (self.functions.items) |fe| {
            if (std.mem.eql(u8, fe.name, name)) return fe.row;
        }
        return null;
    }

    pub fn all(self: *const Analyzer) []const FunctionEffect {
        return self.functions.items;
    }

    /// Copy every visible export and its final transitive effect result into
    /// an owned table. Call this only after `analyze` completes.
    pub fn exportEffects(self: *const Analyzer) !ExportEffects {
        const reaches_recursion = try self.recursionReachability();
        defer self.allocator.free(reaches_recursion);
        return self.exportEffectsWithReachability(reaches_recursion, &.{}, &.{});
    }

    /// `writes_state` is empty, or holds one entry per function: whether that
    /// function reaches one of `write_nodes`. `write_nodes` are the verifier's
    /// module-state writes. An export row of a function that reaches one, and a
    /// holder export that reaches one or whose initializer holds one, carries
    /// `writes_module_state`.
    fn exportEffectsWithReachability(
        self: *const Analyzer,
        reaches_recursion: []const bool,
        writes_state: []const bool,
        write_nodes: []const NodeIndex,
    ) !ExportEffects {
        std.debug.assert(reaches_recursion.len == self.functions.items.len);
        std.debug.assert(writes_state.len == 0 or writes_state.len == self.functions.items.len);
        var count: usize = 0;
        for (self.functions.items) |fe| {
            if (fe.exported) count += 1;
        }
        for (self.module_bindings.items) |mb| {
            if (mb.exported and mb.name != null) count += 1;
        }
        if (count == 0) return .{};

        // No verifier write: nothing to compute and nothing to allocate.
        const holder_writes: []const bool = if (write_nodes.len == 0)
            &.{}
        else
            try self.holderWritesState(writes_state, write_nodes);
        defer if (holder_writes.len > 0) self.allocator.free(holder_writes);

        const entries = try self.allocator.alloc(ExportEffectEntry, count);
        var filled: usize = 0;
        errdefer {
            for (entries[0..filled]) |entry| self.allocator.free(entry.name);
            self.allocator.free(entries);
        }

        for (self.functions.items, 0..) |fe, function_index| {
            if (!fe.exported) continue;
            // `computeBaseEffects` already set `function_value_escape` on every
            // function row of an escaping module.
            var row = fe.row;
            row.recursive = reaches_recursion[function_index];
            if (writes_state.len > 0 and writes_state[function_index]) row.writes_module_state = true;
            entries[filled] = .{
                .name = try self.allocator.dupe(u8, fe.name),
                .effect = .{ .callable = row },
            };
            filled += 1;
        }
        for (self.module_bindings.items, 0..) |mb, binding_index| {
            if (!mb.exported) continue;
            const name = mb.name orelse continue;
            var effect = self.moduleExportEffect(&mb, reaches_recursion);
            if (binding_index < holder_writes.len and holder_writes[binding_index]) {
                switch (effect) {
                    .callable, .data => |*row| row.writes_module_state = true,
                    .blocked => {},
                }
            }
            entries[filled] = .{
                .name = try self.allocator.dupe(u8, name),
                .effect = effect,
            };
            filled += 1;
        }
        std.debug.assert(filled == entries.len);
        return .{ .entries = entries };
    }

    /// For each module binding, whether it holds a module-state write: one of
    /// `write_nodes` sits inside its initializer, or a function it holds
    /// reaches one (`writes_state`), or a binding it mentions (an alias) does.
    /// The inline arrow in `{ bump: () => { count = count + 1; } }` is no
    /// recorded function, so the initializer test is the only one that sees
    /// it. The caller frees the slice.
    fn holderWritesState(
        self: *const Analyzer,
        writes_state: []const bool,
        write_nodes: []const NodeIndex,
    ) ![]bool {
        const found = try self.allocator.alloc(bool, self.module_bindings.items.len);
        errdefer self.allocator.free(found);
        @memset(found, false);
        if (write_nodes.len == 0) return found;
        for (self.module_bindings.items, found) |mb, *entry| {
            for (write_nodes) |write| {
                if (self.ir_view.subtreeContains(mb.init_node, write)) {
                    entry.* = true;
                    break;
                }
            }
            if (entry.*) continue;
            for (mb.users.keys()) |user_idx| {
                if (user_idx < writes_state.len and writes_state[user_idx]) {
                    entry.* = true;
                    break;
                }
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (self.module_bindings.items, found) |mb, *entry| {
                if (entry.*) continue;
                for (mb.refs.keys()) |ref_idx| {
                    if (!found[ref_idx]) continue;
                    entry.* = true;
                    changed = true;
                    break;
                }
            }
        }
        return found;
    }

    fn moduleExportEffect(
        self: *const Analyzer,
        mb: *const ModuleBinding,
        reaches_recursion: []const bool,
    ) ExportEffect {
        if (mb.blocked_value) return .blocked;
        if (mb.holds) {
            var row = mb.row;
            for (mb.users.keys()) |user_idx| {
                const user = self.functions.items[user_idx];
                row = row.merge(user.row);
                if (reaches_recursion[user_idx]) row.recursive = true;
            }
            // A holder in an escaping module can be called through the escape.
            if (self.function_value_escape != null) row.function_value_escape = true;
            return .{ .callable = row };
        }
        if (mb.safe_data or self.isDataExport(mb.name)) return .{ .data = mb.row };
        return .blocked;
    }

    fn isDataExport(self: *const Analyzer, name: ?[]const u8) bool {
        const wanted = name orelse return false;
        for (self.data_exports) |data_export| {
            if (std.mem.eql(u8, data_export, wanted)) return true;
        }
        return false;
    }

    /// Compute recursion reachability for every function together.
    ///
    /// Each function starts with its own recursion flag. Reverse propagation
    /// follows call edges only. Function-value references never create
    /// recursion.
    fn recursionReachability(self: *const Analyzer) ![]bool {
        const function_count = self.functions.items.len;
        const reaches_recursion = try self.allocator.alloc(bool, function_count);
        errdefer self.allocator.free(reaches_recursion);
        for (self.functions.items, 0..) |function, index| {
            reaches_recursion[index] = function.row.recursive;
        }

        var remaining = function_count;
        while (remaining > 0) : (remaining -= 1) {
            var changed = false;
            for (0..function_count) |caller_index| {
                if (reaches_recursion[caller_index]) continue;
                for (self.calleesOf(caller_index)) |callee_index| {
                    if (!reaches_recursion[callee_index]) continue;
                    reaches_recursion[caller_index] = true;
                    changed = true;
                    break;
                }
            }
            if (!changed) break;
        }
        return reaches_recursion;
    }

    // ----- internal -----

    /// Resolve the index to read: the injected one, or a private one built on
    /// first use.
    fn resolveFacts(self: *Analyzer) !*const module_facts_mod.ModuleFacts {
        if (self.facts) |f| return f;
        if (self.owned_facts == null) {
            self.owned_facts = try module_facts_mod.ModuleFacts.build(
                self.allocator,
                self.ir_view,
                self.atoms,
                self.manifest_registry,
            );
        }
        return &self.owned_facts.?;
    }

    fn collectFunctions(self: *Analyzer, root: NodeIndex) !void {
        try self.collectFunctionsIn(root, false);
    }

    fn collectFunctionsIn(self: *Analyzer, node: NodeIndex, exported: bool) WalkError!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;
        switch (tag) {
            .program => {
                const block = self.ir_view.getBlock(node) orelse return;
                for (0..block.stmts_count) |i| {
                    try self.collectFunctionsIn(self.ir_view.getListIndex(block.stmts_start, @intCast(i)), exported);
                }
            },
            .export_decl => {
                const export_decl = self.ir_view.getExportDecl(node) orelse return;
                try self.collectFunctionsIn(export_decl.declaration, true);
            },
            .function_decl => {
                const decl = self.ir_view.getVarDecl(node) orelse return;
                try self.recordNamedFunction(decl.binding, node, decl.init, exported);
            },
            .var_decl => {
                const decl = self.ir_view.getVarDecl(node) orelse return;
                if (decl.init != null_node and self.isFunctionNode(decl.init)) {
                    try self.recordNamedFunction(decl.binding, node, decl.init, exported);
                }
            },
            // Scope boundary: a declaration inside an `if` or loop body, or in
            // a function body, is not module-level, so it is not collected
            // here. It is caught downstream rather than ignored: a call to an
            // uncollected function resolves to no user function, which sets
            // `EffectRow.lower_bound` and refuses the ceiling. Missing it costs
            // precision, never soundness.
            .if_stmt, .for_of_stmt, .function_expr, .arrow_function => {},
            // Any other tag passes each child it holds back to this walk, so a
            // new node kind is read by default.
            else => {
                var children = self.ir_view.expressionChildren(node);
                while (children.next()) |child| try self.collectFunctionsIn(child, false);
            },
        }
    }

    fn recordNamedFunction(
        self: *Analyzer,
        binding: ir.BindingRef,
        decl_node: NodeIndex,
        fn_node: NodeIndex,
        exported: bool,
    ) !void {
        const func = self.ir_view.getFunction(fn_node) orelse return;
        const name = self.resolveAtomName(binding.name_atom) orelse return;
        const key = packBindingKey(binding.scope_id, binding.slot);
        const idx = self.functions.items.len;
        try self.functions.append(self.allocator, .{
            .name = name,
            .binding_key = key,
            .decl_node = decl_node,
            .body_node = func.body,
            .exported = exported,
        });
        try self.user_fn_by_slot.put(self.allocator, binding.slot, idx);
    }

    /// Build the row and function set of every module-level binding whose
    /// initializer is not a function. A function body that mentions such a
    /// binding is charged what it holds (`chargeModuleBinding`).
    ///
    /// Charging at the reference matters because a module-level object or
    /// alias reaches a handler through names the handler never spells out as
    /// the function: `ops.save()`, `helper(ops)`, `save()` for
    /// `const save = cacheSet`. The initializer is walked as a function body
    /// is, closures included, so a write that sits in callee position inside
    /// a closure is charged too.
    ///
    /// Every binding is registered before any initializer is walked, so a
    /// closure may mention a binding declared further down. The sets are then
    /// closed over module-to-module references until nothing grows.
    fn computeModuleBindings(self: *Analyzer, root: NodeIndex) !void {
        try self.registerModuleBindings(root, false);
        const count = self.module_bindings.items.len;
        if (count == 0) return;

        for (0..count) |i| {
            const mb = &self.module_bindings.items[i];
            var scratch: std.AutoHashMapUnmanaged(usize, void) = .empty;
            defer scratch.deinit(self.allocator);
            self.module_acc = mb;
            defer self.module_acc = null;
            self.holding_names.clearRetainingCapacity();
            const before = self.fn_value_count;
            try self.walkBaseExpr(mb.init_node, module_scope_owner, &mb.row, &scratch);
            mb.holds = self.fn_value_count != before;
            mb.data_candidate = self.isSafeDataShape(mb.init_node);
            mb.safe_data = mb.data_candidate and mb.refs.count() == 0;
            // The closure below merges the references in binding order.
            const Ascending = struct {
                indexes: []const usize,

                pub fn lessThan(order: @This(), a: usize, b: usize) bool {
                    return order.indexes[a] < order.indexes[b];
                }
            };
            mb.refs.sort(Ascending{ .indexes = mb.refs.keys() });
        }

        var changed = true;
        while (changed) {
            changed = false;
            for (self.module_bindings.items, 0..) |*mb, i| {
                for (mb.refs.keys()) |j| {
                    const other = &self.module_bindings.items[j];
                    // R4 for a closure in this initializer: a member call
                    // through a binding that holds a function is a lower
                    // bound, including a binding reached through itself.
                    if (mb.rooted_calls.contains(j) and other.holds and !mb.row.lower_bound) {
                        mb.row.lower_bound = true;
                        changed = true;
                    }
                    if (i == j) continue;
                    var merged = mb.row.merge(other.row);
                    // Whether a binding is recursive is no property of the
                    // functions it holds.
                    merged.recursive = mb.row.recursive;
                    if (!merged.eql(mb.row)) {
                        mb.row = merged;
                        changed = true;
                    }
                    if (other.holds and !mb.holds) {
                        mb.holds = true;
                        changed = true;
                    }
                    if (other.blocked_value and !mb.blocked_value) {
                        mb.blocked_value = true;
                        changed = true;
                    }
                    for (other.users.keys()) |user| {
                        const gop = try mb.users.getOrPut(self.allocator, user);
                        if (!gop.found_existing) changed = true;
                    }
                }
                if (mb.data_candidate and !mb.safe_data) {
                    var all_data = true;
                    for (mb.refs.keys()) |ref_idx| {
                        if (!self.module_bindings.items[ref_idx].safe_data) {
                            all_data = false;
                            break;
                        }
                    }
                    if (all_data) {
                        mb.safe_data = true;
                        changed = true;
                    }
                }
            }
        }
    }

    fn registerModuleBindings(self: *Analyzer, node: NodeIndex, exported: bool) WalkError!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;
        switch (tag) {
            .program => {
                const block = self.ir_view.getBlock(node) orelse return;
                for (0..block.stmts_count) |i| {
                    try self.registerModuleBindings(self.ir_view.getListIndex(block.stmts_start, @intCast(i)), exported);
                }
            },
            .export_decl => {
                const export_decl = self.ir_view.getExportDecl(node) orelse return;
                try self.registerModuleBindings(export_decl.declaration, true);
            },
            .var_decl => {
                const decl = self.ir_view.getVarDecl(node) orelse return;
                // A function-valued initializer is a unit with its own row;
                // `userFnOf` already resolves a reference to it.
                if (decl.init == null_node or self.isFunctionNode(decl.init)) return;
                const key = packBindingKey(decl.binding.scope_id, decl.binding.slot);
                const idx = self.module_bindings.items.len;
                try self.module_bindings.append(self.allocator, .{
                    .key = key,
                    .name = self.resolveAtomName(decl.binding.name_atom),
                    .init_node = decl.init,
                    .exported = exported,
                });
                try self.module_by_key.put(self.allocator, key, idx);
            },
            // Scope boundary: only a top-level `var_decl` binds a module value.
            // A binding inside a block, an `if` or loop body, or a function
            // body is local to it. Statements at module scope run at load, not
            // per request.
            .block, .if_stmt, .for_of_stmt, .function_expr, .arrow_function => {},
            // Any other tag passes each child it holds back to this walk, so a
            // new node kind is read by default.
            else => {
                var children = self.ir_view.expressionChildren(node);
                while (children.next()) |child| try self.registerModuleBindings(child, false);
            },
        }
    }

    /// Return true only for an initializer whose syntax proves a non-callable
    /// value. Module aliases become data after their dependencies also prove
    /// data. Calls and member reads remain blocked because they can return a
    /// function even when the initializer walk observes no function value.
    fn isSafeDataShape(self: *const Analyzer, node: NodeIndex) bool {
        if (node == null_node) return false;
        const tag = self.ir_view.getTag(node) orelse return false;
        return switch (tag) {
            .lit_int, .lit_float, .lit_string, .lit_bool, .lit_null, .lit_undefined => true,
            .identifier => blk: {
                const binding = self.ir_view.getBinding(node) orelse break :blk false;
                if (self.moduleBindingOf(binding) != null) break :blk true;
                const imported = self.importOf(binding) orelse break :blk false;
                if (!isRelativeModule(imported.module)) break :blk false;
                const supplied = self.importedEffect(imported.slot) orelse break :blk false;
                break :blk switch (supplied) {
                    .data => true,
                    .callable, .blocked => false,
                };
            },
            .unary_op => blk: {
                const unary = self.ir_view.getUnary(node) orelse break :blk false;
                break :blk self.isSafeDataShape(unary.operand);
            },
            .binary_op => blk: {
                const binary = self.ir_view.getBinary(node) orelse break :blk false;
                break :blk self.isSafeDataShape(binary.left) and self.isSafeDataShape(binary.right);
            },
            .ternary => blk: {
                const ternary = self.ir_view.getTernary(node) orelse break :blk false;
                break :blk self.isSafeDataShape(ternary.condition) and
                    self.isSafeDataShape(ternary.then_branch) and
                    self.isSafeDataShape(ternary.else_branch);
            },
            .spread => blk: {
                const operand = self.ir_view.getOptValue(node) orelse break :blk false;
                break :blk self.isSafeDataShape(operand);
            },
            .array_literal => blk: {
                const array = self.ir_view.getArray(node) orelse break :blk false;
                for (0..array.elements_count) |i| {
                    const item = self.ir_view.getListIndex(array.elements_start, @intCast(i));
                    if (!self.isSafeDataShape(item)) break :blk false;
                }
                break :blk true;
            },
            .object_literal => blk: {
                const object_value = self.ir_view.getObject(node) orelse break :blk false;
                for (0..object_value.properties_count) |i| {
                    const prop_idx = self.ir_view.getListIndex(object_value.properties_start, @intCast(i));
                    const prop = self.ir_view.getProperty(prop_idx) orelse break :blk false;
                    if (!self.isSafeDataShape(prop.value)) break :blk false;
                }
                break :blk true;
            },
            // exhaustive: calls, member reads, functions, and other unproved
            // shapes cannot establish data. Their exports remain blocked.
            else => false,
        };
    }

    /// The module-level binding a reference names, or null.
    fn moduleBindingOf(self: *const Analyzer, binding: ir.BindingRef) ?usize {
        if (!slotIsAtom(binding)) return null;
        return self.module_by_key.get(packBindingKey(binding.scope_id, binding.slot));
    }

    /// Charge a reference to a function-holding module binding: its row joins
    /// the owner's and every user function it holds gets a value edge. While
    /// the module pass itself is walking, the reference is only recorded for
    /// the closure over module-to-module references.
    fn chargeModuleBinding(
        self: *Analyzer,
        binding: ir.BindingRef,
        owner: usize,
        row: *EffectRow,
        seen_users: *const std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        const idx = self.moduleBindingOf(binding) orelse return;
        if (self.module_acc) |acc| {
            try acc.refs.put(self.allocator, idx, {});
            return;
        }
        const mb = &self.module_bindings.items[idx];
        if (!mb.holds) return;
        self.fn_value_count += 1;
        var merged = row.merge(mb.row);
        merged.recursive = row.recursive;
        row.* = merged;
        for (mb.users.keys()) |user| try self.addValueEdge(user, owner, seen_users);
    }

    fn computeBaseEffects(self: *Analyzer) !void {
        const fn_count = self.functions.items.len;
        try self.callee_starts.resize(self.allocator, fn_count + 1);
        try self.value_starts.resize(self.allocator, fn_count + 1);
        for (0..fn_count) |i| {
            self.callee_starts.items[i] = @intCast(self.callee_storage.items.len);
            self.value_starts.items[i] = @intCast(self.value_storage.items.len);
            self.seen_values.clearRetainingCapacity();
            self.holding_names.clearRetainingCapacity();
            var seen_users: std.AutoHashMapUnmanaged(usize, void) = .empty;
            defer seen_users.deinit(self.allocator);
            var row: EffectRow = .{};
            try self.walkBaseExpr(self.functions.items[i].body_node, i, &row, &seen_users);
            if (std.mem.eql(u8, self.functions.items[i].name, "handler")) {
                try self.contributeRouteRoots(i, &row, &seen_users);
            }
            // A function value that escapes anywhere in the module reaches
            // every function: any call may go through it.
            if (self.function_value_escape != null) row.function_value_escape = true;
            self.functions.items[i].row = row;
            // Snapshot the direct capability set before propagation unions in
            // the rows of transitively-called user functions.
            self.functions.items[i].direct_caps = row.capabilities;
        }
        self.callee_starts.items[fn_count] = @intCast(self.callee_storage.items.len);
        self.value_starts.items[fn_count] = @intCast(self.value_storage.items.len);
    }

    fn calleeCount(self: *const Analyzer, fn_idx: usize) u32 {
        return self.callee_starts.items[fn_idx + 1] - self.callee_starts.items[fn_idx];
    }

    /// Direct callees of function `fn_idx`, as indices into `functions` -
    /// the public view of the CSR-encoded call graph.
    pub fn calleesOf(self: *const Analyzer, fn_idx: usize) []const usize {
        const start = self.callee_starts.items[fn_idx];
        const end = self.callee_starts.items[fn_idx + 1];
        return self.callee_storage.items[start..end];
    }

    /// Functions that function `fn_idx` references as values without calling
    /// them. A reachability walk must follow these as well as `calleesOf`: a
    /// referenced helper can be called, so counting it reachable is the
    /// conservative direction.
    pub fn valueRefsOf(self: *const Analyzer, fn_idx: usize) []const usize {
        const start = self.value_starts.items[fn_idx];
        const end = self.value_starts.items[fn_idx + 1];
        return self.value_storage.items[start..end];
    }

    const WalkError = std.mem.Allocator.Error;

    fn walkBaseStmt(
        self: *Analyzer,
        node: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;
        switch (tag) {
            .program, .block => {
                const block = self.ir_view.getBlock(node) orelse return;
                for (0..block.stmts_count) |i| {
                    try self.walkBaseStmt(self.ir_view.getListIndex(block.stmts_start, @intCast(i)), owner, row, seen_users);
                }
            },
            .if_stmt => {
                const if_stmt = self.ir_view.getIfStmt(node) orelse return;
                try self.walkBaseExpr(if_stmt.condition, owner, row, seen_users);
                try self.walkBaseStmt(if_stmt.then_branch, owner, row, seen_users);
                try self.walkBaseStmt(if_stmt.else_branch, owner, row, seen_users);
            },
            .for_of_stmt => {
                const for_iter = self.ir_view.getForIter(node) orelse return;
                try self.walkBaseExpr(for_iter.iterable, owner, row, seen_users);
                try self.walkBaseStmt(for_iter.body, owner, row, seen_users);
            },
            .return_stmt => {
                if (self.ir_view.getOptValue(node)) |value| {
                    try self.walkBaseExpr(value, owner, row, seen_users);
                }
            },
            .expr_stmt => {
                if (self.ir_view.getOptValue(node)) |value| {
                    // A statement's value is thrown away. Split from
                    // `return_stmt`, whose value is the result, because the
                    // determinism rule below turns on exactly that difference.
                    const saved = self.discarded_call;
                    self.discarded_call = value;
                    defer self.discarded_call = saved;
                    try self.walkBaseExpr(value, owner, row, seen_users);
                }
            },
            .var_decl => {
                const decl = self.ir_view.getVarDecl(node) orelse return;
                // A function value created in a body is charged to that body,
                // initializer or not. `collectFunctionsIn` reads top-level
                // statements only, so a closure declared here is no unit's
                // row; skipping it here too left its effects in nobody's.
                // Passed on as a value (`items.forEach(w)`) it then charged
                // nothing, and the owner proved `read_only` for a write.
                if (decl.init != null_node) {
                    const before = self.fn_value_count;
                    try self.walkBaseExpr(decl.init, owner, row, seen_users);
                    // The binding now holds a function value, so a member call
                    // through it reaches code this walk cannot name.
                    if (self.fn_value_count != before) {
                        try self.holding_names.put(self.allocator, decl.binding.name_atom, {});
                    }
                }
            },
            else => try self.walkBaseExpr(node, owner, row, seen_users),
        }
    }

    fn walkBaseExpr(
        self: *Analyzer,
        node: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;
        switch (tag) {
            .program, .block, .if_stmt, .for_of_stmt, .return_stmt, .expr_stmt, .var_decl => {
                try self.walkBaseStmt(node, owner, row, seen_users);
            },
            .binary_op => {
                const bin = self.ir_view.getBinary(node) orelse return;
                try self.walkBaseExpr(bin.left, owner, row, seen_users);
                try self.walkBaseExpr(bin.right, owner, row, seen_users);
            },
            .unary_op => {
                const un = self.ir_view.getUnary(node) orelse return;
                try self.walkBaseExpr(un.operand, owner, row, seen_users);
            },
            // The parser stores a spread operand in word `a`, read by
            // `getOptValue`. `getUnary` reads word `b` and found nothing.
            .spread => {
                const operand = self.ir_view.getOptValue(node) orelse return;
                try self.walkBaseExpr(operand, owner, row, seen_users);
            },
            // A failed `assert` returns its error expression, so both the
            // condition and the error expression run.
            .assert_stmt => {
                const assertion = self.ir_view.getAssertStmt(node) orelse return;
                try self.walkBaseExpr(assertion.condition, owner, row, seen_users);
                try self.walkBaseExpr(assertion.error_expr, owner, row, seen_users);
            },
            .ternary => {
                const ternary = self.ir_view.getTernary(node) orelse return;
                try self.walkBaseExpr(ternary.condition, owner, row, seen_users);
                try self.walkBaseExpr(ternary.then_branch, owner, row, seen_users);
                try self.walkBaseExpr(ternary.else_branch, owner, row, seen_users);
            },
            .call => {
                try self.handleCall(node, owner, row, seen_users);
                const call = self.ir_view.getCall(node) orelse return;
                // A bare identifier callee was resolved and charged by
                // `handleCall`. Walking it as a value reference as well would
                // charge an import twice, and a discarded `logInfo(...)` would
                // lose the sink exemption that call carries: the leaf charge
                // has no discarded-call context. Every other callee shape
                // (`items.filter(a).map(b)`, `f().g()`, `o.f`) is walked.
                if (self.ir_view.getTag(call.callee) != .identifier) {
                    try self.walkBaseExpr(call.callee, owner, row, seen_users);
                }
                for (0..call.args_count) |i| {
                    const arg = self.ir_view.getListIndex(call.args_start, @intCast(i));
                    // A named helper handed to a callback slot (`items.map(fmt)`)
                    // is called, but never through a call node this walk can
                    // see: the callee is `items.map`, and `fmt` is only an
                    // argument. Without an edge here the helper's capabilities
                    // stay out of the caller's row entirely. This stays a call
                    // edge, not a value reference: recursion through a callback
                    // (`a` maps `b`, `b` calls `a`) is real recursion.
                    try self.recordFunctionValueArg(arg, owner, row, seen_users);
                    try self.walkBaseExpr(arg, owner, row, seen_users);
                }
            },
            .member_access, .optional_chain, .computed_access => {
                const member = self.ir_view.getMember(node) orelse return;
                try self.walkBaseExpr(member.object, owner, row, seen_users);
                if (member.computed != null_node) try self.walkBaseExpr(member.computed, owner, row, seen_users);
            },
            .assignment => {
                const assign = self.ir_view.getAssignment(node) orelse return;
                try self.walkBaseExpr(assign.target, owner, row, seen_users);
                try self.walkBaseExpr(assign.value, owner, row, seen_users);
            },
            .array_literal => {
                const arr = self.ir_view.getArray(node) orelse return;
                for (0..arr.elements_count) |i| {
                    try self.walkBaseExpr(self.ir_view.getListIndex(arr.elements_start, @intCast(i)), owner, row, seen_users);
                }
            },
            .object_literal => {
                const obj = self.ir_view.getObject(node) orelse return;
                for (0..obj.properties_count) |i| {
                    const prop_idx = self.ir_view.getListIndex(obj.properties_start, @intCast(i));
                    // An `object_spread` member keeps its operand in word `a`,
                    // not in a property value slot.
                    if (self.ir_view.getTag(prop_idx) == .object_spread) {
                        if (self.ir_view.getOptValue(prop_idx)) |operand| {
                            try self.walkBaseExpr(operand, owner, row, seen_users);
                        }
                        continue;
                    }
                    const prop = self.ir_view.getProperty(prop_idx) orelse continue;
                    try self.walkBaseExpr(prop.value, owner, row, seen_users);
                }
            },
            .match_expr => {
                const match = self.ir_view.getMatchExpr(node) orelse return;
                try self.walkBaseExpr(match.discriminant, owner, row, seen_users);
                for (0..match.arms_count) |i| {
                    const arm_idx = self.ir_view.getListIndex(match.arms_start, @intCast(i));
                    const arm = self.ir_view.getMatchArm(arm_idx) orelse continue;
                    try self.walkBaseExpr(arm.body, owner, row, seen_users);
                }
            },
            // Anonymous closures inherit their enclosing function's effect row
            // by-design: callbacks passed to map/filter run inside the caller.
            .function_expr, .arrow_function => {
                self.countFunctionValue(node);
                if (self.ir_view.getFunction(node)) |func| {
                    try self.walkBaseStmt(func.body, owner, row, seen_users);
                }
            },
            // A function value is charged where it is referenced, wherever it
            // goes next: a callback slot, a local alias, an object member, an
            // array element. Charging only at argument position left every
            // other route (`const f = cacheSet; items.forEach(f)`,
            // `{ f: w }.f()`) proving `read_only` for a write.
            .identifier => try self.chargeValueReference(node, owner, row, seen_users),
            // exhaustive: a tag without an arm above descends into every
            // expression child from the shared map. A leaf has no child and
            // yields nothing.
            else => {
                var children = self.ir_view.expressionChildren(node);
                while (children.next()) |child| {
                    try self.walkBaseExpr(child, owner, row, seen_users);
                }
            },
        }
    }

    fn handleCall(
        self: *Analyzer,
        node: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        const call = self.ir_view.getCall(node) orelse return;

        if (self.calleeObjectProperty(call.callee)) |op| {
            if (isNonDeterministic(op.object, op.property)) {
                row.deterministic = false;
                row.pure = false;
            }
        }

        // `found.handler(...)` is an indirect call, but a stable literal
        // `routerMatch` table makes its target set finite. Add every resolved
        // route to the owner's call graph. An unstable table, route value, or
        // selected result leaves the row as a lower bound, so no property can
        // treat missing route effects as proof that they are absent.
        if (try self.contributeRouteDispatch(call.callee, owner, row, seen_users)) return;

        try self.markCallThroughHolder(call.callee, row);

        const callee_tag = self.ir_view.getTag(call.callee) orelse {
            row.lower_bound = true;
            return;
        };
        if (callee_tag != .identifier) {
            // Direct method calls (`s.toUpperCase()`, `items.map(...)`,
            // `[a, b].join("")`, `Response.text(...)`) use `.member_access` or
            // `.optional_chain`; `markCallThroughHolder` already flags those
            // whose receiver holds a function value. Inline IIFEs have their
            // body walked directly in `walkBaseExpr`. Every other
            // non-identifier callee — computed/indexed dispatch (`fns[0]()`,
            // `obj[k]()`), calling a call result (`getFn()()`), or conditional
            // callees (`(c ? f : g)()`) — invokes an unresolved function value.
            switch (callee_tag) {
                .member_access, .optional_chain, .function_expr, .arrow_function => {},
                else => row.lower_bound = true,
            }
            return;
        }
        const binding = self.ir_view.getBinding(call.callee) orelse return;

        if (self.importOf(binding)) |imported| {
            var reached: EffectRow = .{};
            self.insertModuleCapabilities(imported.module, imported.name, &reached);
            row.capabilities.setUnion(reached.capabilities);
            // A call that reads the clock or draws randomness returns something
            // different next time, so the enclosing function is not
            // deterministic. Only `Date.now` and `Math.random` cleared this
            // flag, so `uuid()` reported `deterministic ... PROVEN` - a false
            // proof, and one a handler could then declare in a `Proof<T, P>` and
            // have discharged.
            //
            // Per-export capability rows make this precise: `parseBearer`
            // declares the empty set and stays deterministic, while `jwtVerify`
            // declares `.clock` for its exp check and does not. Before those
            // rows every `zttp:auth` call carried the module union and this
            // would have demoted all five exports.
            const effect = self.importEffect(imported.module, imported.name);

            // A write-effect call whose result the statement throws away is a
            // sink, not a source: `logInfo(...)` reads the clock for its
            // timestamp, and that value reaches stderr and stops. It cannot
            // reach the response, so the handler's runs produce the same
            // answer and it stays `deterministic` - and therefore
            // `idempotent`, which is `deterministic and retry_safe` and means
            // "safe under at-least-once delivery". A duplicate log line is not
            // a duplicated side effect anyone is protecting against.
            //
            // This is an approximation, in the same family as the
            // `Date.now`-only rule it extends. It still misses a clock value
            // laundered through a store - `cacheSet(k, Date.now())` then
            // `cacheGet(k)` into the response. Closing that needs the value
            // tracked as a flow label to a response sink, the way
            // `no_secret_leakage` already works; see the roadmap item.
            const result_discarded = node == self.discarded_call;
            const sinks_the_read = result_discarded and effect == .write;
            // Test what this export reaches, not what it adds to the row: a
            // discarded `logInfo` earlier in the body leaves `.clock` in the row
            // without demoting it, and a later clock read would add nothing.
            if (!sinks_the_read and (reachesVaryingSource(reached.capabilities) or
                importExportVaries(imported.module, imported.name)))
            {
                row.deterministic = false;
            }
            row.pure = false;
            // A `.write`-classified export modifies external state; that
            // demotes the enclosing function's `read_only` capsule property.
            if (effect == .write) row.writes = true;
            if ((!isRelativeModule(imported.module) and reached.capabilities.contains(.network)) or
                isFetchExport(imported.module, imported.name))
            {
                row.has_egress = true;
            }
            if (std.mem.eql(u8, imported.module, cache_module_specifier) and
                std.mem.eql(u8, imported.name, cache_get_export))
            {
                row.cache_reads = true;
            }
            // Same fail-closed answer as `chargeImportValue`: an export of a
            // module no registry knows has no effect class, and `.none` would
            // leave `read_only` proven for a call that may write.
            if (!self.moduleIsKnown(imported.module)) {
                row.writes = true;
                row.has_egress = true;
            }
            if (isRelativeModule(imported.module)) {
                const supplied = self.importedEffect(imported.slot) orelse .blocked;
                if (self.mergeImportedEffect(supplied, true, row)) self.recordImportedWriter(owner, imported);
            }
            return;
        }

        if (self.userFnOf(binding)) |callee_idx| {
            if (callee_idx == owner) {
                // Self-recursion is captured here; non-self cycles are caught
                // during the dedicated detectRecursion pass.
                row.recursive = true;
            }
            try self.addCallEdge(callee_idx, seen_users);
            return;
        }

        // A module-level binding that holds function values
        // (`const save = cacheSet`) is charged what it holds, as a reference
        // would be. The call still goes through a value, so it also falls
        // through to the lower bound below.
        try self.chargeModuleBinding(binding, owner, row, seen_users);

        // Neither an import nor a user function: the call goes through a value.
        // Returning here left the row untouched, which reads downstream as
        // "this callee contributes nothing" - an under-approximation stated
        // with the confidence of a proof.
        if (!self.calleeIsUnresolvable(binding)) return;
        if (try self.contributeDeclaredCallbackRow(binding, owner, row)) return;
        row.lower_bound = true;
    }

    /// A call whose callee is a member or computed access rooted at a binding
    /// that holds function values (`ops.save()`, `o["f"]()`) runs a function
    /// this walk did not resolve at the call. The functions it can reach are
    /// charged at the reference, but no call edge exists, so the row is a
    /// lower bound: recursion through `ops.a()` leaves no cycle for
    /// `detectRecursion`, and `total` must not be proven for it. A receiver
    /// that holds no function (`s.toUpperCase()`, `items.map(...)`) is
    /// unchanged. Inside a module initializer the answer waits for the closure
    /// over module bindings, so the call is recorded instead.
    fn markCallThroughHolder(self: *Analyzer, callee: NodeIndex, row: *EffectRow) WalkError!void {
        var node = callee;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            const tag = self.ir_view.getTag(node) orelse return;
            switch (tag) {
                .member_access, .optional_chain, .computed_access => {
                    // Reaching the root of an access chain needs at least one
                    // step: a bare identifier callee is `handleCall`'s own.
                    node = (self.ir_view.getMember(node) orelse return).object;
                },
                .identifier => break,
                .object_literal => {
                    if (steps > 0) row.lower_bound = true;
                    return;
                },
                // exhaustive: only an access chain rooted at an identifier
                // names a binding. A chain rooted at a call or array literal
                // (`items.filter(a).map(b)`, `[a, b].join("")`) may invoke a
                // standard method; its function values are charged where they
                // are referenced by the callee walk.
                else => return,
            }
        }
        if (steps == 0) return;
        const binding = self.ir_view.getBinding(node) orelse return;
        if (slotIsAtom(binding)) {
            const idx = self.moduleBindingOf(binding) orelse return;
            if (self.module_acc) |acc| {
                try acc.rooted_calls.put(self.allocator, idx, {});
            } else if (self.module_bindings.items[idx].holds) {
                row.lower_bound = true;
            }
            return;
        }
        if (self.holding_names.contains(binding.name_atom)) row.lower_bound = true;
    }

    fn contributeRouteDispatch(
        self: *Analyzer,
        callee: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!bool {
        const facts = try self.resolveFacts();
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, facts);
        var targets = try resolver.resolveDispatch(self.allocator, callee) orelse return false;
        defer targets.deinit(self.allocator);

        try self.contributeRouteTargets(targets.functions.items, targets.unresolved, owner, row, seen_users);
        return true;
    }

    fn contributeRouteRoots(
        self: *Analyzer,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        const facts = try self.resolveFacts();
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, facts);
        var roots = try resolver.routeRoots(self.allocator);
        defer roots.deinit(self.allocator);
        try self.contributeRouteTargets(roots.functions.items, roots.unresolved, owner, row, seen_users);
    }

    fn contributeRouteTargets(
        self: *Analyzer,
        targets: []const NodeIndex,
        unresolved: bool,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (unresolved) row.lower_bound = true;
        for (targets) |fn_node| {
            if (self.functionIndex(fn_node)) |callee_idx| {
                if (callee_idx == owner) row.recursive = true;
                try self.addCallEdge(callee_idx, seen_users);
                continue;
            }

            // An inline route function has no named FunctionEffect row. Walk
            // its body into the dispatching owner so its direct effects and
            // calls to named helpers still contribute to the owner's row.
            const func = self.ir_view.getFunction(fn_node) orelse {
                row.lower_bound = true;
                continue;
            };
            const active = try self.inline_route_stack.getOrPut(self.allocator, fn_node);
            if (active.found_existing) {
                row.recursive = true;
                row.lower_bound = true;
                continue;
            }
            defer _ = self.inline_route_stack.remove(fn_node);
            try self.walkBaseStmt(func.body, owner, row, seen_users);
        }
    }

    fn functionIndex(self: *const Analyzer, fn_node: NodeIndex) ?usize {
        const func = self.ir_view.getFunction(fn_node) orelse return null;
        for (self.functions.items, 0..) |function, index| {
            if (function.body_node == func.body) return index;
        }
        return null;
    }

    /// D2 section 4's I3: a function type carries an effect ceiling, so a call
    /// through a value of that type contributes the type's declared row rather
    /// than defeating the analysis.
    ///
    /// A function type with no capsule declares the empty row - spec 6.5's
    /// "its callback MUST be pure" made representable - so a pure-typed
    /// callback contributes nothing and is not a lower bound. Returns true when
    /// the declared type answered; false leaves the caller to fail closed.
    fn contributeDeclaredCallbackRow(
        self: *Analyzer,
        binding: ir.BindingRef,
        owner: usize,
        row: *EffectRow,
    ) WalkError!bool {
        if (binding.kind != .argument) return false;
        const env = self.type_env orelse return false;
        const param_type = self.declaredParamType(env, binding, owner) orelse return false;
        if (env.pool.getTag(param_type) != .t_function) return false;

        const ret = env.pool.getFunctionInfo(param_type).ret;
        if (ret == type_pool_mod.null_type_idx) return true; // no capsule: empty row

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(self.allocator);
        const status = try env.extractEffectMembers(ret, &names);
        // A payload that is not a closed union of string literals recovers no
        // names, which is indistinguishable from no annotation. ZTS511 exists
        // because that difference matters; fail closed rather than read the
        // empty list as a pure callback.
        if (status.non_literal) return false;

        if (names.items.len == 0) return true; // no capsule: the empty row

        var declared = CapabilitySet.empty;
        for (names.items) |name| {
            const cap = std.meta.stringToEnum(Capability, name) orelse return false;
            declared.insert(cap);
        }
        row.capabilities.setUnion(declared);
        // Same demotions a direct module call makes: reaching a capability is
        // not pure, reaching a varying source is not deterministic, and
        // capabilities that permit writes, egress, or cache reads must demote
        // those effect flags conservatively so a callback cannot launder them.
        if (reachesVaryingSource(declared)) row.deterministic = false;
        var cap_it = declared.iterator();
        while (cap_it.next()) |cap| {
            switch (cap) {
                .network => {
                    row.has_egress = true;
                    row.writes = true;
                },
                .sqlite, .filesystem, .stderr, .runtime_callback, .clock => {
                    row.writes = true;
                },
                .policy_check => {
                    row.writes = true;
                    row.cache_reads = true;
                },
                .env, .random, .crypto => {},
            }
        }
        row.pure = false;
        return true;
    }

    /// The declared type of `binding`, which names a parameter of the function
    /// at `owner`. Read from the owner's signature rather than the binding
    /// table, so it does not depend on the type checker's parameter pass
    /// having run.
    fn declaredParamType(
        self: *const Analyzer,
        env: *const type_env_mod.TypeEnv,
        binding: ir.BindingRef,
        owner: usize,
    ) ?type_pool_mod.TypeIndex {
        if (owner >= self.functions.items.len) return null;
        const decl_node = self.functions.items[owner].decl_node;

        const fn_node = blk: {
            const tag = self.ir_view.getTag(decl_node) orelse return null;
            if (tag == .function_expr or tag == .arrow_function) break :blk decl_node;
            break :blk (self.ir_view.getVarDecl(decl_node) orelse return null).init;
        };
        const reference = env.functionTypeRef(self.ir_view, fn_node) orelse return null;
        const sig = env.getFunctionSignature(reference) orelse return null;
        const func = self.ir_view.getFunction(fn_node) orelse return null;

        for (0..func.params_count) |i| {
            if (i >= sig.param_count) return null;
            const param_idx = self.ir_view.getListIndex(func.params_start, @intCast(i));
            const pb = self.ir_view.paramBinding(param_idx) orelse continue;
            if (pb.scope_id == binding.scope_id and pb.slot == binding.slot) return sig.param_types[i];
        }
        return null;
    }

    /// Charge a function value at the identifier that references it, in any
    /// position but a bare callee (`handleCall` charges that one, with the
    /// discarded-call context the sink exemption needs).
    ///
    /// An import is charged to the row as a call to it would be. A user
    /// function other than the owner gets a value edge, so its row reaches the
    /// owner through `propagate` without making the owner recursive. Like the
    /// callback-argument edge this over-approximates: holding a function is
    /// taken as calling it, which can only reject, never wrongly certify.
    fn chargeValueReference(
        self: *Analyzer,
        node: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        const binding = self.ir_view.getBinding(node) orelse return;
        if (self.importOf(binding)) |imported| {
            if (isRelativeModule(imported.module)) {
                const supplied = self.importedEffect(binding.slot) orelse .blocked;
                switch (supplied) {
                    .data => {},
                    .callable => self.countFunctionValue(node),
                    .blocked => {
                        self.countFunctionValue(node);
                        if (self.module_acc) |acc| acc.blocked_value = true;
                    },
                }
            } else {
                self.countFunctionValue(node);
            }
            self.chargeImportValue(imported, owner, row);
            return;
        }
        if (self.userFnOf(binding)) |callee_idx| {
            self.countFunctionValue(node);
            try self.addValueEdge(callee_idx, owner, seen_users);
            return;
        }
        try self.chargeModuleBinding(binding, owner, row, seen_users);
    }

    fn countFunctionValue(self: *Analyzer, node: NodeIndex) void {
        if (!self.callback_slots.contains(node)) self.fn_value_count += 1;
    }

    /// Record a value edge from the function being walked to `callee_idx`. A
    /// callee already recorded as a call edge needs none: `propagate` merges
    /// that row already.
    fn addValueEdge(
        self: *Analyzer,
        callee_idx: usize,
        owner: usize,
        seen_users: *const std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (callee_idx == owner) return;
        if (self.module_acc) |acc| {
            try acc.users.put(self.allocator, callee_idx, {});
            return;
        }
        if (seen_users.contains(callee_idx)) return;
        const gop = try self.seen_values.getOrPut(self.allocator, callee_idx);
        if (!gop.found_existing) try self.value_storage.append(self.allocator, callee_idx);
    }

    /// Put an imported export's effects in `row` without a call node: the
    /// capabilities, clock or randomness, write, and egress it reaches. The
    /// determinism test reads the export's own set, not the row's delta, for
    /// the reason the doc note on `reachesVaryingSource` gives.
    fn chargeImportValue(self: *Analyzer, imported: ImportedFunction, owner: usize, row: *EffectRow) void {
        var reached: EffectRow = .{};
        self.insertModuleCapabilities(imported.module, imported.name, &reached);
        row.capabilities.setUnion(reached.capabilities);
        if (reachesVaryingSource(reached.capabilities) or importExportVaries(imported.module, imported.name)) {
            row.deterministic = false;
        }
        row.pure = false;
        if (self.importEffect(imported.module, imported.name) == .write) row.writes = true;
        if ((!isRelativeModule(imported.module) and reached.capabilities.contains(.network)) or
            isFetchExport(imported.module, imported.name))
        {
            row.has_egress = true;
        }
        if (std.mem.eql(u8, imported.module, cache_module_specifier) and
            std.mem.eql(u8, imported.name, cache_get_export))
        {
            row.cache_reads = true;
        }
        // A module neither registry resolves has no effect class to read, and
        // `importEffect` answers `.none` for it, which would leave `read_only`
        // standing. `insertModuleCapabilities` already grants it every
        // capability; its write and egress classes get the same answer. The
        // case is real: `zts check` does not refuse a `zttp-ext:` specifier
        // that nothing registers.
        if (!self.moduleIsKnown(imported.module)) {
            row.writes = true;
            row.has_egress = true;
        }
        if (isRelativeModule(imported.module)) {
            const supplied = self.importedEffect(imported.slot) orelse .blocked;
            if (self.mergeImportedEffect(supplied, false, row)) self.recordImportedWriter(owner, imported);
        }
    }

    fn importedEffect(self: *const Analyzer, slot: u16) ?ExportEffect {
        for (self.imported_effects) |entry| {
            if (entry.slot == slot) return entry.effect;
        }
        return null;
    }

    /// Merge a supplied sibling result after the relative-import
    /// charge. The charge stays intact, so a clean sibling does not
    /// establish new purity, capability, or determinism claims. Answers true
    /// when a supplied row, and not the blocked fallback, carried
    /// `writes_module_state`: the caller then records the import as the
    /// function's writer cause.
    fn mergeImportedEffect(
        self: *const Analyzer,
        effect: ExportEffect,
        called: bool,
        row: *EffectRow,
    ) bool {
        _ = self;
        const incomplete = EffectRow{
            .capabilities = CapabilitySet.full,
            .pure = false,
            .deterministic = false,
            .writes = true,
            .has_egress = true,
            .lower_bound = true,
            .writes_module_state = true,
        };
        const imported_row = switch (effect) {
            .callable, .data => |supplied| supplied,
            .blocked => incomplete,
        };
        row.* = row.merge(imported_row);
        if (imported_row.lower_bound) row.* = row.merge(incomplete);
        if (called) {
            switch (effect) {
                .data => row.lower_bound = true,
                .callable, .blocked => {},
            }
        }
        return switch (effect) {
            .callable, .data => |supplied| supplied.writes_module_state,
            .blocked => false,
        };
    }

    /// Record `imported` as the first import through which the function at
    /// `owner` reached a writer of module state. A module initializer has no
    /// function to record it on, and a second writer keeps the first.
    fn recordImportedWriter(self: *Analyzer, owner: usize, imported: ImportedFunction) void {
        if (owner >= self.functions.items.len) return;
        const function = &self.functions.items[owner];
        if (function.imported_writer != null) return;
        function.imported_writer = .{ .module = imported.module, .name = imported.name };
    }

    /// Whether some registry answers for `module`'s effect classes. A relative
    /// specifier names a sibling user module, not a registry entry: the
    /// sibling proof context analyzes its body, so it is not unknown here.
    /// Treating it as unknown charged every sibling helper as a writer.
    fn moduleIsKnown(self: *const Analyzer, module: []const u8) bool {
        if (std.mem.startsWith(u8, module, "./") or std.mem.startsWith(u8, module, "../")) return true;
        if (builtin_modules.fromSpecifier(module) != null) return true;
        const registry = self.manifest_registry orelse return false;
        return registry.fromSpecifier(module) != null;
    }

    /// Record a call-graph edge for a bare identifier passed as an argument
    /// that names a user function.
    ///
    /// This over-approximates: an identifier handed to a function is not proof
    /// that it gets called. Over-approximating is the safe direction for a
    /// ceiling - the caller's row gains capabilities it might not reach, which
    /// can only reject, never wrongly certify. Under-approximating is what the
    /// missing edge did.
    ///
    /// A function handed to a call inside its own body (`[n].map(down)` in
    /// `down`) is a self-call, as `handleCall` treats a bare self-call: the
    /// owner row is recursive and the edge is recorded. Skipping it left
    /// `total` proven for a function that applies itself through a builtin.
    fn recordFunctionValueArg(
        self: *Analyzer,
        arg: NodeIndex,
        owner: usize,
        row: *EffectRow,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (self.ir_view.getTag(arg) != .identifier) return;
        const binding = self.ir_view.getBinding(arg) orelse return;
        const callee_idx = self.userFnOf(binding) orelse return;
        if (callee_idx == owner) row.recursive = true;
        try self.addCallEdge(callee_idx, seen_users);
    }

    /// Standard-library methods that call their first argument during the
    /// call and neither return nor keep it (P2).
    const callback_methods = [_][]const u8{
        "map", "filter", "forEach", "reduce", "some", "every", "find", "findIndex", "flatMap", "sort",
    };

    const CallbackImport = struct { module: []const u8, name: []const u8 };

    /// Virtual-module exports that call a function argument during the call
    /// and neither return nor keep it (P2b). Each entry was checked against
    /// its native implementation in `builtins/result.zig`: the callback is
    /// invoked once through `invokeResultCallback`, and only its return value
    /// reaches the result. Add an export only after the same reading.
    const callback_imports = [_]CallbackImport{
        .{ .module = "zttp:result", .name = "mapResult" },
        .{ .module = "zttp:result", .name = "andThen" },
        .{ .module = "zttp:result", .name = "mapError" },
        .{ .module = "zttp:result", .name = "orElse" },
    };

    const FunctionValueRef = struct {
        /// The name is a `let` (or `var`) binding. It can be assigned a
        /// different function, so no position closes a reference to it.
        reassignable: bool,
    };

    const DeclaredFunctions = std.AutoHashMapUnmanaged(u16, bool);

    /// Find the first function value in the module that sits outside the
    /// closed positions, and record it in `function_value_escape`.
    ///
    /// The call graph holds an edge for a call by name, for a function handed
    /// to a builtin that calls it, and for a route function a stable
    /// `routerMatch` dispatches. Every other way a function value can travel -
    /// a property, an element, a return, a `let`, an argument to a user
    /// function - hides a call from `detectRecursion`. This scan does not try
    /// to follow those. It finds that a function value is in such a place, and
    /// the module then proves no termination claim.
    ///
    /// The closed positions are:
    /// - P0: the declaration of a function literal (`function f`, or `const`
    ///   or `let` with an arrow or function initializer).
    /// - P1: the callee of a call by name, when the name is not a `let`.
    /// - P2: the first argument of `R.m(...)` with `m` in `callback_methods`,
    ///   when `R` is not a module binding that holds functions, and the
    ///   argument is a function literal, an import, or a collected function.
    /// - P2b: the callback argument (argument 1) of an export in
    ///   `callback_imports`, under the same rule for the argument.
    /// - P3: a property value of a module `const` object literal whose every
    ///   reference is the first argument of a `routerMatch` call, when every
    ///   route dispatch in the module is stable.
    /// - P4: the direct arrow node of a lowered fluent-match callback arm.
    ///
    /// The scan reads every node, so a construct the walkers above never enter
    /// (a `match` arm, a `for...of` body, a nested closure, a module
    /// initializer) cannot hide a function value. A body-local holder
    /// (`const o = { f: g }; o.map(h)`) needs no separate test for P2: its
    /// initializer already holds a function value outside P0 to P3, which is
    /// an escape of its own.
    fn scanFunctionValueEscapes(self: *Analyzer) WalkError!void {
        self.function_value_escape = null;
        self.callback_slots.clearRetainingCapacity();
        const node_count = self.ir_view.nodeCount();
        if (node_count == 0) return;
        const closed = try self.allocator.alloc(bool, node_count);
        defer self.allocator.free(closed);
        @memset(closed, false);

        // P0, and the names declared with a function literal. The value is
        // true when some declaration of the name is reassignable.
        var declared: DeclaredFunctions = .empty;
        defer declared.deinit(self.allocator);
        for (0..node_count) |index| {
            const node: NodeIndex = @intCast(index);
            const tag = self.ir_view.getTag(node) orelse continue;
            if (tag != .var_decl and tag != .function_decl) continue;
            const decl = self.ir_view.getVarDecl(node) orelse continue;
            if (decl.init == null_node or decl.init >= node_count) continue;
            if (!self.isFunctionLiteral(decl.init)) continue;
            closed[decl.init] = true;
            const gop = try declared.getOrPut(self.allocator, decl.binding.name_atom);
            if (!gop.found_existing) gop.value_ptr.* = false;
            if (tag == .var_decl and decl.kind != .@"const") gop.value_ptr.* = true;
        }

        // P1, P2, and P2b.
        // A raw intrinsic call means semantic validation did not lower it.
        // Keep the module conservative until that required boundary runs.
        var unlowered_intrinsic: ?FunctionValueEscape = null;
        for (0..node_count) |index| {
            const node: NodeIndex = @intCast(index);
            const tag = self.ir_view.getTag(node) orelse continue;
            if (tag != .call) continue;
            const call = self.ir_view.getCall(node) orelse continue;
            const callee_tag = self.ir_view.getTag(call.callee) orelse continue;
            if (callee_tag == .identifier) {
                if (self.compilerIntrinsicRef(call.callee)) {
                    const binding = self.ir_view.getBinding(call.callee) orelse continue;
                    const loc = self.ir_view.getLoc(call.callee);
                    const candidate: FunctionValueEscape = .{
                        .line = if (loc) |value| value.line else 0,
                        .column = if (loc) |value| value.column else 0,
                        .name = self.resolveAtomName(binding.name_atom) orelse "a compiler intrinsic",
                    };
                    if (unlowered_intrinsic) |current| {
                        if (candidate.line < current.line or
                            (candidate.line == current.line and candidate.column < current.column))
                        {
                            unlowered_intrinsic = candidate;
                        }
                    } else unlowered_intrinsic = candidate;
                } else if (self.functionValueRef(call.callee, &declared)) |ref| {
                    if (!ref.reassignable) closed[call.callee] = true;
                }
                // Only the callback slot (argument 1) is closed. Each combinator
                // returns its first argument unchanged when that argument is
                // not a native Result (`resultMap` and its siblings in
                // `builtins/result.zig`), so a function there comes back out as
                // a value with no call-graph edge.
                if (call.args_count > 1 and self.isCallbackImport(call.callee)) {
                    try self.closeCallbackSlot(self.ir_view.getListIndex(call.args_start, 1), &declared, closed);
                }
            } else if (callee_tag == .member_access and call.args_count > 0 and
                self.isCallbackMethod(call.callee))
            {
                try self.closeCallbackSlot(self.ir_view.getListIndex(call.args_start, 0), &declared, closed);
            }
        }

        // P4. Intrinsic validation records only direct arrows as callback
        // arms. The runtime invokes the selected arrow and retains no function
        // value, while `walkBaseExpr` charges its body to the enclosing row.
        for (0..node_count) |index| {
            const arm_node: NodeIndex = @intCast(index);
            if (self.ir_view.getTag(arm_node) != .match_arm) continue;
            const arm = self.ir_view.getMatchArm(arm_node) orelse continue;
            if (arm.kind != .callback or arm.body >= node_count) continue;
            if (self.ir_view.getTag(arm.body) != .arrow_function) continue;
            closed[arm.body] = true;
            try self.callback_slots.put(self.allocator, arm.body, {});
        }

        // P3.
        try self.closeRouteTables(&declared, closed);

        var first = unlowered_intrinsic;
        for (0..node_count) |index| {
            const node: NodeIndex = @intCast(index);
            // A sibling's escaped function value comes back as a call result
            // (`const v = make(); useIt(v)`), which no position here can see,
            // so any reference to that sibling escapes, even a closed callee.
            // A sibling with no known result fails closed the same way.
            if (closed[index] and !self.referencesEscapingSibling(node)) continue;
            const tag = self.ir_view.getTag(node) orelse continue;
            const name: []const u8 = switch (tag) {
                .function_expr, .arrow_function => blk: {
                    const func = self.ir_view.getFunction(node) orelse break :blk "an anonymous function";
                    if (func.name_atom == 0) break :blk "an anonymous function";
                    break :blk self.resolveAtomName(func.name_atom) orelse "an anonymous function";
                },
                .identifier => blk: {
                    _ = self.functionValueRef(node, &declared) orelse continue;
                    const binding = self.ir_view.getBinding(node) orelse continue;
                    break :blk self.resolveAtomName(binding.name_atom) orelse "a function";
                },
                // exhaustive: only a function literal or a reference to a
                // function value can escape. Other nodes hold no function.
                else => continue,
            };
            // A node with no location still escapes. Report line 0 so the
            // refusal stands without a place to point at.
            const loc = self.ir_view.getLoc(node);
            const line: u32 = if (loc) |l| l.line else 0;
            const column: u32 = if (loc) |l| l.column else 0;
            if (first) |current| {
                if (line > current.line or (line == current.line and column >= current.column)) continue;
            }
            // A closed node reaches here only through an escaping sibling.
            const cause: FunctionValueEscape.Cause = if (closed[index]) .sibling else .value;
            first = .{ .line = line, .column = column, .name = name, .cause = cause };
        }
        self.function_value_escape = first;
    }

    /// Whether `node` names a relative import whose module lets a function value
    /// escape, or whose result was not supplied. Only the `callable` row of an
    /// escaping sibling carries the flag; a `data` export holds no function.
    fn referencesEscapingSibling(self: *const Analyzer, node: NodeIndex) bool {
        if (self.ir_view.getTag(node) != .identifier) return false;
        const binding = self.ir_view.getBinding(node) orelse return false;
        const imported = self.importOf(binding) orelse return false;
        if (!isRelativeModule(imported.module)) return false;
        const supplied = self.importedEffect(imported.slot) orelse return true;
        return switch (supplied) {
            .callable => |row| row.function_value_escape,
            .data => false,
            .blocked => true,
        };
    }

    fn isFunctionLiteral(self: *const Analyzer, node: NodeIndex) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        return tag == .function_expr;
    }

    /// Whether the identifier `node` names a function value: an import that is
    /// not known to be data, a collected user function, or a name declared
    /// with a function literal in some body. A parameter is not one, even
    /// when it shares a name with a declared function: the value it holds came
    /// from a call argument that was itself judged.
    fn functionValueRef(self: *const Analyzer, node: NodeIndex, declared: *const DeclaredFunctions) ?FunctionValueRef {
        if (self.ir_view.getTag(node) != .identifier) return null;
        if (self.compilerIntrinsicRef(node)) return null;
        const binding = self.ir_view.getBinding(node) orelse return null;
        if (self.importOf(binding)) |imported| {
            if (isRelativeModule(imported.module)) {
                const supplied = self.importedEffect(imported.slot) orelse return .{ .reassignable = false };
                switch (supplied) {
                    .data => return null,
                    .callable, .blocked => {},
                }
            }
            return .{ .reassignable = false };
        }
        const is_user_function = self.userFnOf(binding) != null;
        if (!is_user_function and (binding.kind == .argument or !declared.contains(binding.name_atom))) {
            return null;
        }
        return .{ .reassignable = declared.get(binding.name_atom) orelse false };
    }

    fn compilerIntrinsicRef(self: *const Analyzer, node: NodeIndex) bool {
        if (self.ir_view.getTag(node) != .identifier) return false;
        const binding = self.ir_view.getBinding(node) orelse return false;
        const imported = self.importOf(binding) orelse return false;
        return builtin_modules.findIntrinsic(imported.module, imported.name) != null;
    }

    /// Close `arg` when it is a function literal, or a reference that no
    /// assignment can change to an import or a collected function.
    ///
    /// A callback slot is closed only where `recordFunctionValueArg` gives the
    /// callee a call-graph edge, and that edge exists only for a collected
    /// function. A function declared in a body (`function g` or `const g = ...`
    /// inside another function) has none: `xs.map(g)` inside `g` left no cycle
    /// and proved `total` and `cost_bounded` for a recursion without end. Such
    /// a reference stays open, so the final pass reports it as an escape.
    fn closeFunctionArgument(
        self: *const Analyzer,
        arg: NodeIndex,
        declared: *const DeclaredFunctions,
        closed: []bool,
    ) void {
        if (arg >= closed.len) return;
        const tag = self.ir_view.getTag(arg) orelse return;
        switch (tag) {
            .function_expr, .arrow_function => closed[arg] = true,
            .identifier => {
                const ref = self.functionValueRef(arg, declared) orelse return;
                if (ref.reassignable) return;
                const binding = self.ir_view.getBinding(arg) orelse return;
                if (self.importOf(binding) == null and self.userFnOf(binding) == null) return;
                closed[arg] = true;
            },
            // exhaustive: any other expression is not a function value, or
            // holds one the final pass judges on its own.
            else => {},
        }
    }

    /// Close `arg` in a slot whose function the builtin calls and then drops.
    fn closeCallbackSlot(
        self: *Analyzer,
        arg: NodeIndex,
        declared: *const DeclaredFunctions,
        closed: []bool,
    ) WalkError!void {
        self.closeFunctionArgument(arg, declared, closed);
        if (arg < closed.len and closed[arg]) try self.callback_slots.put(self.allocator, arg, {});
    }

    /// Whether `callee` is `R.m` with `m` a builtin that calls its first
    /// argument (P2). A receiver that is a module binding holding functions
    /// may define its own `m`, so it does not qualify.
    fn isCallbackMethod(self: *const Analyzer, callee: NodeIndex) bool {
        const member = self.ir_view.getMember(callee) orelse return false;
        const method = self.resolveAtomName(member.property) orelse return false;
        var listed = false;
        for (callback_methods) |name| {
            if (std.mem.eql(u8, name, method)) listed = true;
        }
        if (!listed) return false;

        var receiver = member.object;
        while (true) {
            const tag = self.ir_view.getTag(receiver) orelse return true;
            switch (tag) {
                .member_access, .optional_chain, .computed_access => {
                    receiver = (self.ir_view.getMember(receiver) orelse return true).object;
                },
                .identifier => break,
                // exhaustive: a receiver rooted at a call or a literal names
                // no module binding, so nothing can hold a user-defined `m`.
                else => return true,
            }
        }
        const binding = self.ir_view.getBinding(receiver) orelse return true;
        const idx = self.moduleBindingOf(binding) orelse return true;
        return !self.module_bindings.items[idx].holds;
    }

    fn isCallbackImport(self: *const Analyzer, callee: NodeIndex) bool {
        const binding = self.ir_view.getBinding(callee) orelse return false;
        const imported = self.importOf(binding) orelse return false;
        for (callback_imports) |entry| {
            if (std.mem.eql(u8, entry.module, imported.module) and
                std.mem.eql(u8, entry.name, imported.name)) return true;
        }
        return false;
    }

    fn isRouterMatchImport(self: *const Analyzer, callee: NodeIndex) bool {
        if (self.ir_view.getTag(callee) != .identifier) return false;
        const binding = self.ir_view.getBinding(callee) orelse return false;
        const imported = self.importOf(binding) orelse return false;
        return std.mem.eql(u8, imported.module, "zttp:router") and
            std.mem.eql(u8, imported.name, "routerMatch");
    }

    /// P3. A module `const` object literal is a route table when every
    /// reference to it is the first argument of a `routerMatch` call and every
    /// route dispatch in the module is stable. Its property values are then
    /// reached only through `contributeRouteDispatch`, which gives each one a
    /// call-graph edge, and they are closed.
    fn closeRouteTables(
        self: *Analyzer,
        declared: *const DeclaredFunctions,
        closed: []bool,
    ) WalkError!void {
        const Candidate = struct { key: u32, table: NodeIndex, disqualified: bool = false };
        var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
        defer candidates.deinit(self.allocator);
        var table_args: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        defer table_args.deinit(self.allocator);

        for (0..closed.len) |index| {
            const node: NodeIndex = @intCast(index);
            const tag = self.ir_view.getTag(node) orelse continue;
            switch (tag) {
                .var_decl => {
                    const decl = self.ir_view.getVarDecl(node) orelse continue;
                    if (decl.kind != .@"const" or decl.init == null_node) continue;
                    if (self.ir_view.getTag(decl.init) != .object_literal) continue;
                    if (self.moduleBindingOf(decl.binding) == null) continue;
                    try candidates.append(self.allocator, .{
                        .key = packBindingKey(decl.binding.scope_id, decl.binding.slot),
                        .table = decl.init,
                    });
                },
                .call => {
                    const call = self.ir_view.getCall(node) orelse continue;
                    if (call.args_count == 0 or !self.isRouterMatchImport(call.callee)) continue;
                    try table_args.put(self.allocator, self.ir_view.getListIndex(call.args_start, 0), {});
                },
                // exhaustive: only a declaration or a call can start a table.
                else => {},
            }
        }
        if (candidates.items.len == 0 or table_args.count() == 0) return;
        if (!try self.routeDispatchesStable()) return;

        for (0..closed.len) |index| {
            const node: NodeIndex = @intCast(index);
            if (self.ir_view.getTag(node) != .identifier) continue;
            const binding = self.ir_view.getBinding(node) orelse continue;
            if (!slotIsAtom(binding)) continue;
            const key = packBindingKey(binding.scope_id, binding.slot);
            for (candidates.items) |*candidate| {
                if (candidate.key == key and !table_args.contains(node)) candidate.disqualified = true;
            }
        }

        for (candidates.items) |candidate| {
            if (candidate.disqualified) continue;
            const table = self.ir_view.getObject(candidate.table) orelse continue;
            for (0..table.properties_count) |i| {
                const property_node = self.ir_view.getListIndex(table.properties_start, @intCast(i));
                if (self.ir_view.getTag(property_node) != .object_property) continue;
                const property = self.ir_view.getProperty(property_node) orelse continue;
                self.closeFunctionArgument(property.value, declared, closed);
            }
        }
    }

    /// Whether every `routerMatch` table and every dispatch through its result
    /// resolves to a closed set of functions. This is the answer
    /// `contributeRouteDispatch` and `contributeRouteRoots` act on: an
    /// unresolved one marks the row a lower bound, so a route function is not
    /// a reliable call-graph edge.
    fn routeDispatchesStable(self: *Analyzer) WalkError!bool {
        const facts = try self.resolveFacts();
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, facts);
        var roots = try resolver.routeRoots(self.allocator);
        defer roots.deinit(self.allocator);
        if (roots.unresolved) return false;
        for (0..self.ir_view.nodeCount()) |index| {
            const node: NodeIndex = @intCast(index);
            const tag = self.ir_view.getTag(node) orelse continue;
            if (tag != .call) continue;
            const call = self.ir_view.getCall(node) orelse continue;
            var targets = (try resolver.resolveDispatch(self.allocator, call.callee)) orelse continue;
            defer targets.deinit(self.allocator);
            if (targets.unresolved) return false;
        }
        return true;
    }

    /// Record a call edge from the function being walked. While the module
    /// pass walks an initializer the edge belongs to that binding instead: it
    /// becomes one of the functions a reference to the binding charges.
    fn addCallEdge(
        self: *Analyzer,
        callee_idx: usize,
        seen_users: *std.AutoHashMapUnmanaged(usize, void),
    ) WalkError!void {
        if (self.module_acc) |acc| {
            try acc.users.put(self.allocator, callee_idx, {});
            return;
        }
        const gop = try seen_users.getOrPut(self.allocator, callee_idx);
        if (!gop.found_existing) try self.callee_storage.append(self.allocator, callee_idx);
    }

    /// The import a reference names, or null.
    ///
    /// Module import records use slots, and only a module-level binding carries
    /// an atom as its slot. A function local or parameter restarts at slot 0, so
    /// the fifth local of a handler shares slot 4 with whichever module
    /// binding happens to have atom 4 (`length`, for one). A slot-only lookup
    /// resolved that local to the import, charged it that import's row, and
    /// returned before `calleeIsUnresolvable` could mark the row a lower
    /// bound: the same handler was refused or proved depending on what an
    /// unrelated import was called. A module binding referenced from inside a
    /// nested closure is still `.global`, not `.upvalue`, so the filter does not
    /// lose it. A reference that precedes its declaration (`a` calling a later
    /// `b`) resolves as `.undeclared_global`, whose slot is also the atom, so
    /// that kind passes too; dropping it stopped mutual recursion being found.
    fn importOf(self: *const Analyzer, binding: ir.BindingRef) ?ImportedFunction {
        const facts = self.facts orelse if (self.owned_facts) |*owned| owned else return null;
        const record = facts.importForReference(
            binding,
            .module_reference,
            .any,
        ) orelse return null;
        return .{
            .slot = record.slot,
            .module = record.module_specifier,
            .name = record.imported_name,
        };
    }

    /// The collected user function a reference names, or null. Same slot
    /// collision, same filter, as `importOf`.
    fn userFnOf(self: *const Analyzer, binding: ir.BindingRef) ?usize {
        if (!slotIsAtom(binding)) return null;
        return self.user_fn_by_slot.get(binding.slot);
    }

    /// True when a callee identifier names something whose body this cannot
    /// see. A runtime-provided global (`renderToString`, `range`) is resolvable
    /// by name and contributes nothing; a parameter, a local holding a
    /// function, or an unknown global is not.
    fn calleeIsUnresolvable(self: *const Analyzer, binding: ir.BindingRef) bool {
        switch (binding.kind) {
            .global, .undeclared_global => {
                // `slot` is an atom index only for globals, so the name is
                // readable here and nowhere else.
                if (self.resolveAtomName(binding.name_atom)) |name| {
                    if (known_globals.isKnownGlobalFunction(name)) return false;
                }
                return true;
            },
            .local, .upvalue, .argument => return true,
        }
    }

    /// Union the capabilities a call into `module` grants into `row`.
    ///
    /// Both registries answer this: built-ins from the comptime table, partner
    /// `zttp-ext:` modules from the session manifest registry. Resolving only
    /// the built-in table left every partner call carrying no capability at
    /// all, so an extension's authority never appeared in any row, ceiling
    /// check, or budget.
    ///
    /// A module neither registry knows fails closed with every capability.
    /// That is spec rev 4 4.5 ("an unknown module makes the certified build
    /// fail closed") applied at the row level: an unresolvable import is a
    /// missing manifest, and guessing zero authority for it is the same
    /// fail-open in a different place.
    fn insertModuleCapabilities(
        self: *const Analyzer,
        module: []const u8,
        name: []const u8,
        row: *EffectRow,
    ) void {
        if (builtin_modules.fromSpecifier(module)) |mb| {
            // An export that declares its own set is the truthful answer: the
            // module union is an over-approximation, and `zttp:websocket`
            // charging `serializeAttachment` for network and filesystem makes
            // every ceiling over it wrong on its face. An export that declares
            // nothing inherits the module set, so an untightened binding
            // behaves exactly as it did before the field existed.
            if (builtin_modules.findExport(module, name)) |exp| {
                if (exp.func.required_capabilities) |export_caps| {
                    for (export_caps) |cap| row.capabilities.insert(cap);
                    return;
                }
            }
            for (mb.required_capabilities) |cap| row.capabilities.insert(cap);
            return;
        }
        if (self.manifest_registry) |registry| {
            if (registry.fromSpecifier(module)) |manifest| {
                for (manifest.required_capabilities.items) |decl| {
                    row.capabilities.insert(decl.effective);
                }
                return;
            }
        }
        row.capabilities = CapabilitySet.full;
    }

    fn importEffect(self: *const Analyzer, module: []const u8, name: []const u8) module_binding.EffectClass {
        if (builtin_modules.findExport(module, name)) |exp| return exp.func.effect;
        const registry = self.manifest_registry orelse return .none;
        const exp = registry.findExport(module, name) orelse return .none;
        return exp.effect;
    }

    const ObjectProperty = struct { object: []const u8, property: []const u8 };

    /// The receiver and property of a member call, but only when the receiver
    /// is an undeclared global.
    ///
    /// This is the sole feeder of the varying-read check, and it has to apply
    /// the same precondition as `flow_checker.isVaryingGlobalRead`, which
    /// requires `binding.kind == .undeclared_global`. Without it the two halves
    /// of one shared list disagree about what a receiver is: a helper taking a
    /// parameter named `performance` or `Date` and calling `.now()` on it was
    /// refused here while the flow checker correctly ignored it.
    fn calleeObjectProperty(self: *const Analyzer, callee: NodeIndex) ?ObjectProperty {
        if (self.ir_view.getTag(callee) != .member_access) return null;
        const member = self.ir_view.getMember(callee) orelse return null;
        // Tag first: `getBinding` decodes binding fields out of the node's raw
        // data, so calling it on a non-identifier receiver (`f().now()`,
        // `obj[k].now()`) traps on an invalid enum rather than returning null.
        if (self.ir_view.getTag(member.object) != .identifier) return null;
        const binding = self.ir_view.getBinding(member.object) orelse return null;
        // `.global` and `.undeclared_global` are both the builtin; a parameter
        // or local is neither. Accepting only `.undeclared_global` here
        // silently stopped flagging a genuine builtin bound as `.global`, which
        // the ratchet caught as a weakened proof. This matches
        // `contract_builder`'s receiver test.
        if (binding.kind != .global and binding.kind != .undeclared_global) return null;
        const object_name = self.identifierName(member.object) orelse return null;
        const property_name = self.resolveAtomName(member.property) orelse return null;
        return .{ .object = object_name, .property = property_name };
    }

    fn propagate(self: *Analyzer) !void {
        var iter: u8 = 0;
        while (iter < max_iterations) : (iter += 1) {
            var changed = false;
            for (0..self.functions.items.len) |i| {
                const start = self.callee_starts.items[i];
                const count = self.calleeCount(i);
                var merged = self.functions.items[i].row;
                for (0..count) |k| {
                    const callee_idx = self.callee_storage.items[start + k];
                    merged = merged.merge(self.functions.items[callee_idx].row);
                }
                // A referenced function's row reaches the referencing one the
                // same way a called function's does. Recursion is the only
                // field that must not follow a value edge, and it is reset
                // below for both kinds.
                for (self.valueRefsOf(i)) |ref_idx| {
                    merged = merged.merge(self.functions.items[ref_idx].row);
                }
                // Recursion flag on a callee should not necessarily propagate
                // to the caller; reset it back to the caller's own.
                merged.recursive = self.functions.items[i].row.recursive;
                if (!merged.eql(self.functions.items[i].row)) {
                    self.functions.items[i].row = merged;
                    changed = true;
                }
            }
            if (!changed) return;
        }

        // The loop ran out of iterations with the fixed point still moving, so
        // every row here is a snapshot of an unfinished propagation: a callee
        // effect that had not yet reached its caller is absent from the
        // caller's row, and an absent effect reads as "does not have it". That
        // is the shape a proof is read off, so it surfaces as a pass rather
        // than as a failure.
        //
        // `lower_bound` is the existing word for "this row under-reports, so
        // nothing may read it as an over-approximation", which is exactly the
        // state a non-converged pass leaves behind. Marking every row refuses
        // each capsule property instead of answering it from a row that never
        // finished. Reaching this is not expected - convergence is bounded by
        // the longest acyclic chain plus one - but the bound is an assumption
        // about input shape, and an assumption that silently degrades a verdict
        // is the one that has to be made loud.
        for (self.functions.items) |*fe| fe.row.lower_bound = true;
    }

    fn detectRecursion(self: *Analyzer) !void {
        const fn_count = self.functions.items.len;
        if (fn_count == 0) return;
        // Tarjan-style DFS with explicit on-stack marker. Any back edge to a
        // function currently on the stack proves a cycle; mark every function
        // in the active path that participates.
        const State = enum(u2) { unseen, on_stack, done };
        const states = try self.allocator.alloc(State, fn_count);
        defer self.allocator.free(states);
        @memset(states, .unseen);

        const FrameCursor = struct { fn_idx: usize, next_callee: u32 };
        const cursors = try self.allocator.alloc(FrameCursor, fn_count);
        defer self.allocator.free(cursors);

        for (0..fn_count) |start_idx| {
            if (states[start_idx] != .unseen) continue;
            states[start_idx] = .on_stack;
            cursors[0] = .{ .fn_idx = start_idx, .next_callee = 0 };
            var cursor_depth: usize = 1;

            while (cursor_depth > 0) {
                const top = &cursors[cursor_depth - 1];
                const top_idx = top.fn_idx;
                if (top.next_callee >= self.calleeCount(top_idx)) {
                    states[top_idx] = .done;
                    cursor_depth -= 1;
                    continue;
                }
                const start_off = self.callee_starts.items[top_idx];
                const callee_idx = self.callee_storage.items[start_off + top.next_callee];
                top.next_callee += 1;

                switch (states[callee_idx]) {
                    .unseen => {
                        states[callee_idx] = .on_stack;
                        cursors[cursor_depth] = .{ .fn_idx = callee_idx, .next_callee = 0 };
                        cursor_depth += 1;
                    },
                    .on_stack => {
                        // Back edge: mark every cursor frame from `callee_idx`
                        // up to the current top as part of the cycle.
                        var k: usize = 0;
                        while (k < cursor_depth and cursors[k].fn_idx != callee_idx) : (k += 1) {}
                        while (k < cursor_depth) : (k += 1) {
                            self.functions.items[cursors[k].fn_idx].row.recursive = true;
                        }
                    },
                    .done => {},
                }
            }
        }
    }

    fn isFunctionNode(self: *const Analyzer, node: NodeIndex) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        return tag == .function_decl or tag == .function_expr or tag == .arrow_function;
    }

    fn identifierName(self: *const Analyzer, node: NodeIndex) ?[]const u8 {
        if (self.ir_view.getTag(node) != .identifier) return null;
        const binding = self.ir_view.getBinding(node) orelse return null;
        return self.resolveAtomName(binding.name_atom);
    }

    fn resolveAtomName(self: *const Analyzer, atom_value: u32) ?[]const u8 {
        const atom: object.Atom = @fromBackingInt(@intCast(atom_value));
        if (atom.isPredefined()) return atom.toPredefinedName();
        if (self.atoms) |table| return table.getName(atom);
        return null;
    }
};

const ContractProjectionBuilder = struct {
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    facts: *const module_facts_mod.ModuleFacts,
    registry: ?*const manifest_registry_mod.Registry,

    fn build(
        self: *const ContractProjectionBuilder,
        analyzer: *const Analyzer,
        selected_handler: ?NodeIndex,
    ) !ContractEffectFacts {
        const first_handler_index = findFunctionIndex(analyzer.all(), "handler");
        var handler_reachable: []bool = &.{};
        errdefer if (handler_reachable.len > 0) self.allocator.free(handler_reachable);
        if (first_handler_index) |handler_index| {
            handler_reachable = try self.buildHandlerReachability(analyzer, handler_index);
        }

        const summary = if (selected_handler) |handler| blk: {
            const selected_function = self.ir_view.getFunction(handler) orelse
                return error.SelectedHandlerBodyUnavailable;
            var matched = false;
            for (analyzer.all()) |function| {
                if (function.body_node == selected_function.body) {
                    matched = true;
                    break;
                }
            }
            if (!matched) return error.SelectedHandlerEffectMissing;
            break :blk try self.computeSelectedSummary(handler);
        } else self.computeNoHandlerSummary();

        return .{
            .summary = summary,
            .selected_handler = selected_handler,
            .first_handler_index = first_handler_index,
            .handler_reachable = handler_reachable,
        };
    }

    fn buildHandlerReachability(
        self: *const ContractProjectionBuilder,
        analyzer: *const Analyzer,
        handler_index: usize,
    ) ![]bool {
        const functions = analyzer.all();
        const reachable = try self.allocator.alloc(bool, functions.len);
        errdefer self.allocator.free(reachable);
        @memset(reachable, false);

        var stack: std.ArrayListUnmanaged(usize) = .empty;
        defer stack.deinit(self.allocator);
        reachable[handler_index] = true;
        try stack.append(self.allocator, handler_index);
        while (stack.pop()) |current| {
            for ([_][]const usize{ analyzer.calleesOf(current), analyzer.valueRefsOf(current) }) |edges| {
                for (edges) |callee| {
                    if (callee >= reachable.len or reachable[callee]) continue;
                    reachable[callee] = true;
                    try stack.append(self.allocator, callee);
                }
            }
        }
        return reachable;
    }

    fn computeSelectedSummary(
        self: *const ContractProjectionBuilder,
        handler: NodeIndex,
    ) !ContractEffectSummary {
        var summary: ContractEffectSummary = .{};
        var seen_functions: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
        defer seen_functions.deinit(self.allocator);
        try self.includeReachableFunctionEffects(handler, &summary, &seen_functions);

        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, self.facts);
        var roots = try resolver.routeRoots(self.allocator);
        defer roots.deinit(self.allocator);
        if (roots.unresolved) summary.unknown = true;
        for (roots.functions.items) |function| {
            try self.includeReachableFunctionEffects(function, &summary, &seen_functions);
        }
        return summary;
    }

    fn computeNoHandlerSummary(self: *const ContractProjectionBuilder) ContractEffectSummary {
        var summary: ContractEffectSummary = .{};
        for (self.facts.functions.items) |entry| {
            if (builtin_modules.fromSpecifier(entry.module)) |binding| {
                const is_cache = std.mem.eql(u8, binding.specifier, cache_module_specifier);
                for (entry.names.items) |function_name| {
                    summary.has_any_call = true;
                    var matched = false;
                    for (binding.exports) |exported| {
                        if (!std.mem.eql(u8, exported.name, function_name)) continue;
                        matched = true;
                        summary.includeCall(exported.effect);
                        if (exportRequiresNetwork(binding, exported)) summary.includeEgress();
                        break;
                    }
                    if (!matched and isFetchExport(binding.specifier, function_name)) {
                        summary.includeEgress();
                    }
                    if (is_cache and std.mem.eql(u8, function_name, cache_get_export)) {
                        summary.has_cache_read = true;
                    }
                }
                continue;
            }
            const registry = self.registry orelse continue;
            const manifest = registry.fromSpecifier(entry.module) orelse continue;
            var manifest_has_network = false;
            for (manifest.required_capabilities.items) |decl| {
                if (decl.effective == .network) {
                    manifest_has_network = true;
                    break;
                }
            }
            for (entry.names.items) |function_name| {
                summary.has_any_call = true;
                for (manifest.exports.items) |exported| {
                    if (!std.mem.eql(u8, exported.name, function_name)) continue;
                    summary.includeCall(exported.effect);
                    if (manifest_has_network) summary.includeEgress();
                    break;
                }
            }
        }
        return summary;
    }

    /// Walks `node`, and every function it reaches, on an explicit stack. The
    /// summary is a join and `seen_functions` bounds the closure, so visit
    /// order cannot change the result. Depth costs heap, never native frames.
    fn includeReachableFunctionEffects(
        self: *const ContractProjectionBuilder,
        node: NodeIndex,
        summary: *ContractEffectSummary,
        seen_functions: *std.AutoHashMapUnmanaged(NodeIndex, void),
    ) std.mem.Allocator.Error!void {
        var stack: std.ArrayList(NodeIndex) = .empty;
        defer stack.deinit(self.allocator);
        try self.pushReachableFunction(node, seen_functions, &stack);
        try self.drainReachableNodes(&stack, summary, seen_functions);
    }

    fn pushReachableFunction(
        self: *const ContractProjectionBuilder,
        node: NodeIndex,
        seen_functions: *std.AutoHashMapUnmanaged(NodeIndex, void),
        stack: *std.ArrayList(NodeIndex),
    ) std.mem.Allocator.Error!void {
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, self.facts);
        const function_node = resolver.resolveFunctionNode(node) orelse return;
        const result = try seen_functions.getOrPut(self.allocator, function_node);
        if (result.found_existing) return;
        const function = self.ir_view.getFunction(function_node) orelse return;
        try stack.append(self.allocator, function.body);
    }

    fn drainReachableNodes(
        self: *const ContractProjectionBuilder,
        stack: *std.ArrayList(NodeIndex),
        summary: *ContractEffectSummary,
        seen_functions: *std.AutoHashMapUnmanaged(NodeIndex, void),
    ) std.mem.Allocator.Error!void {
        while (stack.pop()) |node| {
            try self.includeReachableNodeEffects(node, summary, seen_functions, stack);
        }
    }

    /// Visits one node and pushes its children. It never recurses.
    fn includeReachableNodeEffects(
        self: *const ContractProjectionBuilder,
        node: NodeIndex,
        summary: *ContractEffectSummary,
        seen_functions: *std.AutoHashMapUnmanaged(NodeIndex, void),
        stack: *std.ArrayList(NodeIndex),
    ) std.mem.Allocator.Error!void {
        if (node == null_node) return;
        const tag = self.ir_view.getTag(node) orelse return;
        switch (tag) {
            .program, .block => {
                const block = self.ir_view.getBlock(node) orelse return;
                for (0..block.stmts_count) |index| {
                    try stack.append(self.allocator, self.ir_view.getListIndex(block.stmts_start, @intCast(index)));
                }
            },
            .if_stmt => {
                const statement = self.ir_view.getIfStmt(node) orelse return;
                try stack.append(self.allocator, statement.condition);
                try stack.append(self.allocator, statement.then_branch);
                try stack.append(self.allocator, statement.else_branch);
            },
            .for_of_stmt => {
                const statement = self.ir_view.getForIter(node) orelse return;
                try stack.append(self.allocator, statement.iterable);
                try stack.append(self.allocator, statement.body);
            },
            .return_stmt, .expr_stmt => {
                if (self.ir_view.getOptValue(node)) |value| {
                    try stack.append(self.allocator, value);
                }
            },
            .var_decl => {
                const declaration = self.ir_view.getVarDecl(node) orelse return;
                if (declaration.init != null_node and !self.isFunctionNode(declaration.init)) {
                    try stack.append(self.allocator, declaration.init);
                }
            },
            .function_decl => {},
            .binary_op => {
                const binary = self.ir_view.getBinary(node) orelse return;
                try stack.append(self.allocator, binary.left);
                try stack.append(self.allocator, binary.right);
            },
            .unary_op => {
                const unary = self.ir_view.getUnary(node) orelse return;
                try stack.append(self.allocator, unary.operand);
            },
            // The parser stores a spread operand in word `a`, read by
            // `getOptValue`. `getUnary` reads word `b` and found nothing.
            .spread => {
                const operand = self.ir_view.getOptValue(node) orelse return;
                try stack.append(self.allocator, operand);
            },
            .assert_stmt => {
                const assertion = self.ir_view.getAssertStmt(node) orelse return;
                try stack.append(self.allocator, assertion.condition);
                try stack.append(self.allocator, assertion.error_expr);
            },
            .ternary => {
                const ternary = self.ir_view.getTernary(node) orelse return;
                try stack.append(self.allocator, ternary.condition);
                try stack.append(self.allocator, ternary.then_branch);
                try stack.append(self.allocator, ternary.else_branch);
            },
            .call => {
                try self.includeReachableCallEffects(node, summary, seen_functions, stack);
                const call = self.ir_view.getCall(node) orelse return;
                try stack.append(self.allocator, call.callee);
                for (0..call.args_count) |index| {
                    try stack.append(self.allocator, self.ir_view.getListIndex(call.args_start, @intCast(index)));
                }
            },
            .member_access, .optional_chain, .computed_access => {
                const member = self.ir_view.getMember(node) orelse return;
                try stack.append(self.allocator, member.object);
                try stack.append(self.allocator, member.computed);
            },
            .assignment => {
                const assignment = self.ir_view.getAssignment(node) orelse return;
                try stack.append(self.allocator, assignment.target);
                try stack.append(self.allocator, assignment.value);
            },
            .array_literal => {
                const array = self.ir_view.getArray(node) orelse return;
                for (0..array.elements_count) |index| {
                    try stack.append(self.allocator, self.ir_view.getListIndex(array.elements_start, @intCast(index)));
                }
            },
            .object_literal => {
                const object_literal = self.ir_view.getObject(node) orelse return;
                for (0..object_literal.properties_count) |index| {
                    const property_node = self.ir_view.getListIndex(
                        object_literal.properties_start,
                        @intCast(index),
                    );
                    // An `object_spread` member keeps its operand in word `a`,
                    // not in a property value slot.
                    if (self.ir_view.getTag(property_node) == .object_spread) {
                        if (self.ir_view.getOptValue(property_node)) |operand| {
                            try stack.append(self.allocator, operand);
                        }
                        continue;
                    }
                    const property = self.ir_view.getProperty(property_node) orelse continue;
                    try stack.append(self.allocator, property.value);
                }
            },
            .match_expr => {
                const match = self.ir_view.getMatchExpr(node) orelse return;
                try stack.append(self.allocator, match.discriminant);
                for (0..match.arms_count) |index| {
                    const arm_node = self.ir_view.getListIndex(match.arms_start, @intCast(index));
                    const arm = self.ir_view.getMatchArm(arm_node) orelse continue;
                    try stack.append(self.allocator, arm.body);
                }
            },
            .function_expr, .arrow_function => {
                const function = self.ir_view.getFunction(node) orelse return;
                try stack.append(self.allocator, function.body);
            },
            // exhaustive: a tag without an arm above descends into every
            // expression child from the shared map. A leaf has no child and
            // yields nothing. Only a call adds a summary fact, in
            // `includeReachableCallEffects`.
            else => {
                var children = self.ir_view.expressionChildren(node);
                while (children.next()) |child| {
                    try stack.append(self.allocator, child);
                }
            },
        }
    }

    fn includeReachableCallEffects(
        self: *const ContractProjectionBuilder,
        node: NodeIndex,
        summary: *ContractEffectSummary,
        seen_functions: *std.AutoHashMapUnmanaged(NodeIndex, void),
        stack: *std.ArrayList(NodeIndex),
    ) std.mem.Allocator.Error!void {
        const call = self.ir_view.getCall(node) orelse return;
        const resolver = route_resolution.Resolver.init(self.ir_view, self.atoms, self.facts);
        if (try resolver.resolveDispatch(self.allocator, call.callee)) |resolved| {
            var targets = resolved;
            defer targets.deinit(self.allocator);
            if (targets.unresolved) summary.unknown = true;
            for (targets.functions.items) |function| {
                try self.pushReachableFunction(function, seen_functions, stack);
            }
            return;
        }

        if (self.ir_view.getTag(call.callee) != .identifier) return;
        const binding = self.ir_view.getBinding(call.callee) orelse return;
        if (binding.kind == .undeclared_global) {
            const name = self.resolveAtomName(binding.name_atom) orelse return;
            if (std.mem.eql(u8, name, fetch_sync_export)) {
                summary.includeEgress();
                return;
            }
        }

        if (self.facts.genericBindingForReference(binding, .module_reference)) |generic| {
            summary.has_any_call = true;
            if (builtin_modules.fromSpecifier(generic.module_specifier)) |module| {
                var matched = false;
                for (module.exports) |exported| {
                    if (!std.mem.eql(u8, exported.name, generic.binding_name)) continue;
                    matched = true;
                    summary.includeCall(exported.effect);
                    if (exportRequiresNetwork(module, exported)) summary.includeEgress();
                    break;
                }
                if (!matched and isFetchExport(generic.module_specifier, generic.binding_name)) {
                    summary.includeEgress();
                }
            }
            if (std.mem.eql(u8, generic.module_specifier, cache_module_specifier) and
                std.mem.eql(u8, generic.binding_name, cache_get_export))
            {
                summary.has_cache_read = true;
            }
            return;
        }

        if (self.registry) |registry| {
            if (self.facts.extensionBindingForReference(binding, .module_reference)) |extension| {
                summary.has_any_call = true;
                const manifest = registry.fromSpecifier(extension.module_specifier) orelse return;
                var has_network = false;
                for (manifest.required_capabilities.items) |decl| {
                    if (decl.effective == .network) {
                        has_network = true;
                        break;
                    }
                }
                for (manifest.exports.items) |exported| {
                    if (!std.mem.eql(u8, exported.name, extension.binding_name)) continue;
                    summary.includeCall(exported.effect);
                    if (has_network) summary.includeEgress();
                    break;
                }
                return;
            }
        }

        if (resolver.resolveFunctionNode(call.callee)) |function| {
            try self.pushReachableFunction(function, seen_functions, stack);
        } else if (resolver.namesMutatedFunction(call.callee)) {
            // An assignment may replace the body that this name runs.
            summary.unknown = true;
        }
    }

    fn isFunctionNode(self: *const ContractProjectionBuilder, node: NodeIndex) bool {
        const tag = self.ir_view.getTag(node) orelse return false;
        return tag == .function_decl or tag == .function_expr or tag == .arrow_function;
    }

    fn resolveAtomName(self: *const ContractProjectionBuilder, atom_value: u32) ?[]const u8 {
        const atom: object.Atom = @fromBackingInt(@intCast(atom_value));
        if (atom.isPredefined()) return atom.toPredefinedName();
        if (self.atoms) |table| return table.getName(atom);
        return null;
    }
};

/// The earlier of two write nodes in source order. A node with no line loses
/// to a node with one.
pub fn earlierWrite(ir_view: IrView, a: ?NodeIndex, b: ?NodeIndex) ?NodeIndex {
    const first = a orelse return b;
    const second = b orelse return a;
    const first_loc = ir_view.getLoc(first) orelse return if (ir_view.getLoc(second) != null) second else first;
    const second_loc = ir_view.getLoc(second) orelse return first;
    if (second_loc.line < first_loc.line) return second;
    if (second_loc.line == first_loc.line and second_loc.column < first_loc.column) return second;
    return first;
}

/// Whether a function reaches a write, and the earliest write that it reaches.
pub const WriteReach = struct {
    reaches: bool = false,
    node: ?NodeIndex = null,
};

/// For each function of `effects`, whether its body, or the body of a function
/// that it calls or references as a value, holds one of `writes`, and the
/// earliest such write. A referenced function counts because holding a
/// function is taken as calling it. This is the one closure over the call
/// graph that module-state writers use: the capsule discharge and the export
/// rows both read it. The caller frees the slice.
pub fn writeReach(
    allocator: std.mem.Allocator,
    effects: *const EffectFacts,
    ir_view: IrView,
    writes: []const NodeIndex,
) ![]WriteReach {
    const functions = effects.all();
    const found = try allocator.alloc(WriteReach, functions.len);
    errdefer allocator.free(found);
    @memset(found, .{});
    if (writes.len == 0) return found;
    for (functions, found) |fe, *entry| {
        for (writes) |write| {
            if (ir_view.subtreeContains(fe.body_node, write)) {
                entry.reaches = true;
                entry.node = earlierWrite(ir_view, entry.node, write);
            }
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (found, 0..) |*entry, index| {
            for ([_][]const usize{ effects.calleesOf(index), effects.valueRefsOf(index) }) |edges| {
                for (edges) |callee| {
                    if (callee >= found.len or !found[callee].reaches) continue;
                    const earliest = earlierWrite(ir_view, entry.node, found[callee].node);
                    if (!entry.reaches or earliest != entry.node) {
                        entry.reaches = true;
                        entry.node = earliest;
                        changed = true;
                    }
                }
            }
        }
    }
    return found;
}

fn findFunctionIndex(functions: []const FunctionEffect, name: []const u8) ?usize {
    for (functions, 0..) |function, index| {
        if (std.mem.eql(u8, function.name, name)) return index;
    }
    return null;
}

/// Run one analyzer and project its completed immutable facts.
pub fn buildEffectFacts(
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    root: NodeIndex,
    options: EffectFactsOptions,
) !EffectFacts {
    const source = options.type_source orelse type_env_mod.ConsumerTypeSource.omitted;
    _ = try source.validate();
    var analyzer = Analyzer.initWithManifestRegistry(
        allocator,
        ir_view,
        atoms,
        options.manifest_registry,
    );
    defer analyzer.deinit();
    analyzer.facts = options.module_facts;
    analyzer.type_source = source;
    analyzer.imported_effects = options.imported_effects;
    analyzer.data_exports = options.data_exports;
    try analyzer.analyze(root);
    var result = try projectEffectFacts(allocator, ir_view, atoms, &analyzer, options);
    errdefer result.deinit(allocator);
    _ = try source.validate();
    return result;
}

fn projectEffectFacts(
    allocator: std.mem.Allocator,
    ir_view: IrView,
    atoms: ?*atom_table.AtomTable,
    analyzer: *const Analyzer,
    options: EffectFactsOptions,
) !EffectFacts {
    var result: EffectFacts = .{};
    errdefer result.deinit(allocator);

    result.functions = try cloneFunctionEffects(allocator, analyzer.functions.items);
    result.callee_starts = try allocator.dupe(u32, analyzer.callee_starts.items);
    result.callee_storage = try allocator.dupe(usize, analyzer.callee_storage.items);
    result.value_starts = try allocator.dupe(u32, analyzer.value_starts.items);
    result.value_storage = try allocator.dupe(usize, analyzer.value_storage.items);
    result.reaches_recursion = try analyzer.recursionReachability();
    // With no verifier write there is nothing to reach, so no table is built.
    var writes_state: []bool = &.{};
    defer if (writes_state.len > 0) allocator.free(writes_state);
    if (options.state_write_nodes.len > 0) {
        const write_reach = try writeReach(allocator, &result, ir_view, options.state_write_nodes);
        defer allocator.free(write_reach);
        writes_state = try allocator.alloc(bool, write_reach.len);
        for (write_reach, writes_state) |reach, *flag| flag.* = reach.reaches;
    }
    result.export_effects = try analyzer.exportEffectsWithReachability(
        result.reaches_recursion,
        writes_state,
        options.state_write_nodes,
    );
    if (analyzer.function_value_escape) |site| {
        result.function_value_escape = .{
            .line = site.line,
            .column = site.column,
            .name = try allocator.dupe(u8, site.name),
            .cause = site.cause,
        };
    }
    switch (options.contract_projection) {
        .unrequested => {},
        .complete => |contract_options| {
            const facts = options.module_facts orelse return error.ContractModuleFactsRequired;
            const builder = ContractProjectionBuilder{
                .allocator = allocator,
                .ir_view = ir_view,
                .atoms = atoms,
                .facts = facts,
                .registry = options.manifest_registry,
            };
            // Build into a local first: assigning `.{ .complete = try ... }`
            // in place sets the tag before the call can fail, and the errdefer
            // above would then free an unwritten payload.
            const contract = try builder.build(analyzer, contract_options.selected_handler);
            result.contract = .{ .complete = contract };
        },
    }
    return result;
}

fn cloneFunctionEffects(
    allocator: std.mem.Allocator,
    source: []const FunctionEffect,
) ![]FunctionEffect {
    if (source.len == 0) return &.{};
    const functions = try allocator.alloc(FunctionEffect, source.len);
    var copied: usize = 0;
    errdefer {
        for (functions[0..copied]) |function| {
            allocator.free(function.name);
            if (function.imported_writer) |writer| {
                allocator.free(writer.module);
                allocator.free(writer.name);
            }
        }
        allocator.free(functions);
    }
    for (source, 0..) |function, index| {
        functions[index] = function;
        functions[index].imported_writer = null;
        functions[index].name = try allocator.dupe(u8, function.name);
        errdefer allocator.free(functions[index].name);
        if (function.imported_writer) |writer| {
            const module = try allocator.dupe(u8, writer.module);
            errdefer allocator.free(module);
            const name = try allocator.dupe(u8, writer.name);
            functions[index].imported_writer = .{ .module = module, .name = name };
        }
        copied += 1;
    }
    return functions;
}

/// Whether `binding.slot` is a name atom rather than a function-local index.
/// Only a module-level binding (`.global`) or a reference to one that is not
/// declared yet (`.undeclared_global`) keys on the atom; `.local`, `.argument`,
/// and `.upvalue` restart at slot 0 in every function.
fn slotIsAtom(binding: ir.BindingRef) bool {
    return binding.kind == .global or binding.kind == .undeclared_global;
}

fn isRelativeModule(module: []const u8) bool {
    return std.mem.startsWith(u8, module, "./") or std.mem.startsWith(u8, module, "../");
}

/// Shares `known_globals.varying_reads` with `flow_checker.isVaryingGlobalRead`
/// rather than keeping a second copy. The two lists drifted apart once already:
/// neither carried `performance.now`, so a handler reading that clock proved
/// `deterministic`.
fn isNonDeterministic(object_name: []const u8, property_name: []const u8) bool {
    return known_globals.isVaryingRead(object_name, property_name);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const JsParser = @import("zts-engine").parser.JsParser;
const module_manifest = @import("zts-engine").module_manifest;

fn analyzeNamedRow(source: []const u8, name: []const u8) !EffectRow {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    var pool = type_pool_mod.TypePool.init(allocator);
    defer pool.deinit(allocator);
    var env = type_env_mod.TypeEnv.init(allocator, &pool);
    defer env.deinit();
    try env.populateSourceTypes(.{ .direct = .{
        .module_path = "/app/effect-inference-test.ts",
        .store = &parser.type_store,
        .ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants),
        .atoms = &atoms,
    } });
    try intrinsic_lowering.validateSource(allocator, &parser, &atoms, &env);
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    return analyzer.lookup(name) orelse error.FunctionNotFound;
}

fn analyzeHandlerRow(source: []const u8) !EffectRow {
    return analyzeNamedRow(source, "handler");
}

test "effect rows merge cache reads" {
    const left = EffectRow{ .cache_reads = true };
    const right = EffectRow{ .writes = true };
    const merged = left.merge(right);

    try testing.expect(merged.cache_reads);
    try testing.expect(merged.writes);
    try testing.expect(merged.eql(.{ .cache_reads = true, .writes = true }));
}

test "module holders retain their effects without an atom table" {
    const allocator = testing.allocator;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try output.writer.writeAll("const padding = [");
    for (0..object.Atom.FIRST_DYNAMIC + 1) |index| {
        if (index != 0) try output.writer.writeAll(",");
        try output.writer.print("\"s{d}\"", .{index});
    }
    try output.writer.writeAll(
        \\];
        \\const ops = { run: id(() => Math.random()) };
        \\function id(g) { return g; }
        \\function handler() { return ops.run(); }
    );
    const source = try output.toOwnedSlice();
    defer allocator.free(source);
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const program = view.getBlock(root) orelse return error.ProgramMissing;
    try testing.expectEqual(@as(u32, 4), program.stmts_count);
    const holder = view.getVarDecl(view.getListIndex(program.stmts_start, 1)) orelse
        return error.HolderMissing;
    try testing.expect(holder.binding.name_atom >= object.Atom.FIRST_DYNAMIC);

    var analyzer = Analyzer.init(allocator, view, null);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    const row = analyzer.lookup("handler") orelse return error.FunctionNotFound;
    try testing.expect(!row.deterministic);
    try testing.expect(!row.pure);
    try testing.expect(row.lower_bound);
}

test "supplied sibling outcomes preserve relative-import charges and add completed effects" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { store, config, absent, pure } from "./helper.ts";
        \\function direct() { return store("k"); }
        \\function callback(items) { return items.forEach(store); }
        \\function value() { return config; }
        \\function callData() { return config(); }
        \\function missing() { return absent(); }
        \\function pureSibling() { return pure(); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer facts.deinit();

    var supplied: [3]ImportedEffect = undefined;
    var supplied_count: usize = 0;
    for (facts.imports.items) |rec| {
        if (std.mem.eql(u8, rec.imported_name, "store")) {
            supplied[supplied_count] = .{
                .slot = rec.slot,
                .effect = .{ .callable = .{
                    .writes = true,
                    .cache_reads = true,
                    .has_egress = true,
                } },
            };
            supplied_count += 1;
        } else if (std.mem.eql(u8, rec.imported_name, "config")) {
            supplied[supplied_count] = .{ .slot = rec.slot, .effect = .{ .data = .{} } };
            supplied_count += 1;
        } else if (std.mem.eql(u8, rec.imported_name, "pure")) {
            supplied[supplied_count] = .{ .slot = rec.slot, .effect = .{ .callable = .{} } };
            supplied_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), supplied_count);

    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    analyzer.facts = &facts;
    analyzer.imported_effects = supplied[0..supplied_count];
    try analyzer.analyze(root);

    const direct = analyzer.lookup("direct") orelse return error.FunctionNotFound;
    try testing.expect(direct.writes);
    try testing.expect(direct.cache_reads);
    try testing.expect(direct.has_egress);
    try testing.expect(!direct.lower_bound);
    try testing.expectEqual(CapabilitySet.full.count(), direct.capabilities.count());
    try testing.expect(!direct.pure);
    try testing.expect(!direct.deterministic);

    const callback = analyzer.lookup("callback") orelse return error.FunctionNotFound;
    try testing.expect(callback.writes);
    try testing.expect(callback.cache_reads);
    try testing.expect(callback.has_egress);

    const value = analyzer.lookup("value") orelse return error.FunctionNotFound;
    try testing.expect(!value.writes);
    try testing.expect(!value.has_egress);
    try testing.expect(!value.lower_bound);
    try testing.expect(!value.pure);
    try testing.expect(!value.deterministic);

    const called_data = analyzer.lookup("callData") orelse return error.FunctionNotFound;
    try testing.expect(called_data.lower_bound);
    try testing.expect(!called_data.writes);

    const missing = analyzer.lookup("missing") orelse return error.FunctionNotFound;
    try testing.expect(missing.writes);
    try testing.expect(missing.has_egress);
    try testing.expect(missing.lower_bound);
    try testing.expectEqual(CapabilitySet.full.count(), missing.capabilities.count());

    const pure = analyzer.lookup("pureSibling") orelse return error.FunctionNotFound;
    try testing.expect(pure.readOnly());
    try testing.expect(!pure.lower_bound);
    try testing.expect(!pure.pure);
    try testing.expect(!pure.deterministic);
    try testing.expectEqual(CapabilitySet.full.count(), pure.capabilities.count());
}

test "effect rows merge and compare writes_module_state" {
    const left = EffectRow{ .writes_module_state = true };
    const right = EffectRow{};

    try testing.expect(left.merge(right).writes_module_state);
    try testing.expect(right.merge(left).writes_module_state);
    try testing.expect(!right.merge(right).writes_module_state);
    try testing.expect(!left.eql(right));
    try testing.expect(left.eql(.{ .writes_module_state = true }));
}

test "a blocked sibling import sets writes_module_state and records no import" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\import { run } from "./helper.ts";
        \\function handler() { return run(); }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer facts.deinit(allocator);

    const row = facts.lookup("handler") orelse return error.FunctionNotFound;
    try testing.expect(row.writes_module_state);
    try testing.expect(facts.all()[0].imported_writer == null);
}

test "writeReach follows call edges and value edges to a write node" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\function writer() { return 1; }
        \\function caller() { return writer(); }
        \\function holder() { const f = writer; return 2; }
        \\function bystander() { return 3; }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer facts.deinit(allocator);

    const writer_index = findFunctionIndex(facts.all(), "writer") orelse return error.FunctionNotFound;
    const reach = try writeReach(allocator, &facts, view, &.{facts.all()[writer_index].body_node});
    defer allocator.free(reach);

    try testing.expect(reach[writer_index].reaches);
    try testing.expect(reach[findFunctionIndex(facts.all(), "caller") orelse return error.FunctionNotFound].reaches);
    try testing.expect(reach[findFunctionIndex(facts.all(), "holder") orelse return error.FunctionNotFound].reaches);
    try testing.expect(!reach[findFunctionIndex(facts.all(), "bystander") orelse return error.FunctionNotFound].reaches);
}

test "export rows carry writes_module_state only for the exports that reach a write node" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\export function writer() { return 1; }
        \\export function relay() { return writer(); }
        \\export function bystander() { return 3; }
        \\export const api = { go: writer };
        \\export const idle = { go: bystander };
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var unmarked = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer unmarked.deinit(allocator);
    const writer_index = findFunctionIndex(unmarked.all(), "writer") orelse return error.FunctionNotFound;
    const nodes = [_]NodeIndex{unmarked.all()[writer_index].body_node};
    var marked = try buildEffectFacts(allocator, view, &atoms, root, .{ .state_write_nodes = &nodes });
    defer marked.deinit(allocator);

    const names = [_][]const u8{ "writer", "relay", "bystander", "api", "idle" };
    for (names) |name| {
        switch (unmarked.export_effects.lookup(name)) {
            .callable => |row| try testing.expect(!row.writes_module_state),
            .data, .blocked => return error.CallableExportExpected,
        }
    }
    const expected = [_]bool{ true, true, false, true, false };
    for (names, expected) |name, flag| {
        switch (marked.export_effects.lookup(name)) {
            .callable => |row| try testing.expectEqual(flag, row.writes_module_state),
            .data, .blocked => return error.CallableExportExpected,
        }
    }
}

test "the first import that carries writes_module_state is recorded on the function" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\import { first, second, quiet } from "./helper.ts";
        \\function direct() { return quiet() + first() + second(); }
        \\function relay() { return direct(); }
        \\function valued() { const f = second; return 1; }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var module_facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer module_facts.deinit();
    var supplied: [3]ImportedEffect = undefined;
    for (module_facts.imports.items, 0..) |record, index| {
        const flagged = !std.mem.eql(u8, record.imported_name, "quiet");
        supplied[index] = .{ .slot = record.slot, .effect = .{ .callable = .{ .writes_module_state = flagged } } };
    }
    try testing.expectEqual(@as(usize, 3), module_facts.imports.items.len);

    var facts = try buildEffectFacts(allocator, view, &atoms, root, .{
        .module_facts = &module_facts,
        .imported_effects = &supplied,
    });
    defer facts.deinit(allocator);

    const direct = facts.all()[findFunctionIndex(facts.all(), "direct") orelse return error.FunctionNotFound];
    const writer = direct.imported_writer orelse return error.ImportedWriterMissing;
    try testing.expectEqualStrings("./helper.ts", writer.module);
    try testing.expectEqualStrings("first", writer.name);
    try testing.expect(direct.row.writes_module_state);

    const relay = facts.all()[findFunctionIndex(facts.all(), "relay") orelse return error.FunctionNotFound];
    try testing.expect(relay.row.writes_module_state);
    try testing.expect(relay.imported_writer == null);

    const valued = facts.all()[findFunctionIndex(facts.all(), "valued") orelse return error.FunctionNotFound];
    const valued_writer = valued.imported_writer orelse return error.ImportedWriterMissing;
    try testing.expectEqualStrings("second", valued_writer.name);
}

test "incomplete sibling rows include possible writes and egress" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\import { run } from "./helper.ts";
        \\function handler() { return run(); }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer facts.deinit();
    try testing.expectEqual(@as(usize, 1), facts.imports.items.len);
    const incomplete = EffectRow{ .lower_bound = true, .cache_reads = true, .recursive = true };
    const outcomes = [_]ExportEffect{
        .{ .callable = incomplete },
        .{ .data = incomplete },
    };
    for (outcomes) |outcome| {
        const imported = [_]ImportedEffect{.{ .slot = facts.imports.items[0].slot, .effect = outcome }};
        var analyzer = Analyzer.init(allocator, view, &atoms);
        defer analyzer.deinit();
        analyzer.facts = &facts;
        analyzer.imported_effects = &imported;
        try analyzer.analyze(root);
        const row = analyzer.lookup("handler") orelse return error.FunctionNotFound;
        try testing.expect(row.lower_bound);
        try testing.expect(row.writes);
        try testing.expect(row.has_egress);
        try testing.expect(row.cache_reads);
        try testing.expect(row.recursive);
        try testing.expect(!row.pure);
        try testing.expect(!row.deterministic);
        try testing.expectEqual(CapabilitySet.full.count(), row.capabilities.count());
    }
}

test "export projection owns names and classifies callables data and blocked values" {
    const allocator = testing.allocator;
    var effects: ExportEffects = undefined;
    {
        var atoms = atom_table.AtomTable.init(allocator);
        defer atoms.deinit();
        const source =
            \\import { cacheGet, cacheSet } from "zttp:cache";
            \\import { fetchSync } from "zttp:fetch";
            \\export function write(k) { cacheSet("ns", k, "v", 10); return 1; }
            \\export function read(k) { return cacheGet("ns", k); }
            \\export function send(url) { return fetchSync(url); }
            \\export const alias = write;
            \\export const holder = { run: alias };
            \\function loop() { return loop(); }
            \\export function reachesLoop() { return loop(); }
            \\export const recursiveHolder = { run: loop };
            \\export const scalar = 7;
            \\export const objectData = { limit: scalar, names: ["a", "b"] };
            \\export const unknown = makeFactory();
            \\function factory() { return write; }
            \\export const factoryResult = factory();
            \\function hidden() { cacheSet("hidden", "k", "v", 10); }
        ;
        var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
        parser.setAtomTable(&atoms);
        defer parser.deinit();
        const root = try parser.parse();
        const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
        var analyzer = Analyzer.init(allocator, view, &atoms);
        defer analyzer.deinit();
        try analyzer.analyze(root);
        effects = try analyzer.exportEffects();
    }
    defer effects.deinit(allocator);

    switch (effects.lookup("write")) {
        .callable => |row| try testing.expect(row.writes),
        else => return error.ExpectedCallableExport,
    }
    switch (effects.lookup("read")) {
        .callable => |row| try testing.expect(row.cache_reads),
        else => return error.ExpectedCallableExport,
    }
    switch (effects.lookup("send")) {
        .callable => |row| try testing.expect(row.has_egress),
        else => return error.ExpectedCallableExport,
    }
    for ([_][]const u8{ "alias", "holder" }) |name| {
        switch (effects.lookup(name)) {
            .callable => |row| try testing.expect(row.writes),
            else => return error.ExpectedCallableExport,
        }
    }
    for ([_][]const u8{ "reachesLoop", "recursiveHolder" }) |name| {
        switch (effects.lookup(name)) {
            .callable => |row| try testing.expect(row.recursive),
            else => return error.ExpectedCallableExport,
        }
    }
    for ([_][]const u8{ "scalar", "objectData" }) |name| {
        switch (effects.lookup(name)) {
            .data => {},
            else => return error.ExpectedDataExport,
        }
    }
    for ([_][]const u8{ "unknown", "factoryResult", "hidden", "missing" }) |name| {
        switch (effects.lookup(name)) {
            .blocked => {},
            else => return error.ExpectedBlockedExport,
        }
    }
}

test "export projection keeps supplied data aliases as data" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { config } from "./config.ts";
        \\export const localConfig = config;
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer facts.deinit();
    const imported = [_]ImportedEffect{.{
        .slot = facts.imports.items[0].slot,
        .effect = .{ .data = .{} },
    }};
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    analyzer.facts = &facts;
    analyzer.imported_effects = &imported;
    try analyzer.analyze(root);
    var effects = try analyzer.exportEffects();
    defer effects.deinit(allocator);

    switch (effects.lookup("localConfig")) {
        .data => {},
        else => return error.ExpectedDataExport,
    }
}

test "export projection closes every allocation failure" {
    const Projection = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var atoms = atom_table.AtomTable.init(allocator);
            defer atoms.deinit();
            var parser = try JsParser.initAdmission(allocator, allocator,
                \\export function first() { return second(); }
                \\export function second() { return 2; }
            , .compile);
            parser.setAtomTable(&atoms);
            defer parser.deinit();
            const root = try parser.parse();
            const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
            var analyzer = Analyzer.init(allocator, view, &atoms);
            defer analyzer.deinit();
            try analyzer.analyze(root);
            var effects = try analyzer.exportEffects();
            defer effects.deinit(allocator);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Projection.run, .{});
}

test "effect facts own immutable call and recursion results" {
    const allocator = testing.allocator;
    var effect_facts: EffectFacts = undefined;
    {
        var atoms = atom_table.AtomTable.init(allocator);
        defer atoms.deinit();
        var parser = try JsParser.initAdmission(allocator, allocator,
            \\export function direct() { return direct(); }
            \\function caller() { return direct(); }
            \\function mutualA() { return mutualB(); }
            \\function mutualB() { return mutualA(); }
            \\function callbackA(xs) { return xs.map(callbackB); }
            \\function callbackB(x) { return callbackA([x]); }
            \\function valueA() { const refs = [valueB]; return refs; }
            \\function valueB() { const refs = [valueA]; return refs; }
            \\function unknown(run) { return run(); }
        , .compile);
        parser.setAtomTable(&atoms);
        defer parser.deinit();
        const root = try parser.parse();
        const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
        effect_facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
    }
    defer effect_facts.deinit(allocator);

    const expected_names = [_][]const u8{
        "direct", "caller", "mutualA", "mutualB", "callbackA", "callbackB", "valueA", "valueB", "unknown",
    };
    try testing.expectEqual(expected_names.len, effect_facts.all().len);
    for (expected_names) |name| try testing.expect(effect_facts.lookup(name) != null);

    var caller_index: ?usize = null;
    var value_index: ?usize = null;
    for (effect_facts.all(), 0..) |function, index| {
        const expected_reach = std.mem.eql(u8, function.name, "direct") or
            std.mem.eql(u8, function.name, "caller") or
            std.mem.eql(u8, function.name, "mutualA") or
            std.mem.eql(u8, function.name, "mutualB") or
            std.mem.eql(u8, function.name, "callbackA") or
            std.mem.eql(u8, function.name, "callbackB");
        try testing.expectEqual(expected_reach, effect_facts.reachesRecursion(function.body_node));
        if (std.mem.eql(u8, function.name, "caller")) caller_index = index;
        if (std.mem.eql(u8, function.name, "valueA")) value_index = index;
    }

    const caller = caller_index orelse return error.FunctionNotFound;
    const value = value_index orelse return error.FunctionNotFound;
    try testing.expectEqual(@as(usize, 1), effect_facts.calleesOf(caller).len);
    try testing.expectEqual(@as(usize, 0), effect_facts.valueRefsOf(caller).len);
    try testing.expectEqual(@as(usize, 0), effect_facts.calleesOf(value).len);
    try testing.expectEqual(@as(usize, 1), effect_facts.valueRefsOf(value).len);
    try testing.expect(!(effect_facts.lookup("caller") orelse return error.FunctionNotFound).recursive);
    try testing.expect((effect_facts.lookup("unknown") orelse return error.FunctionNotFound).lower_bound);
    try testing.expect(!effect_facts.reachesRecursion(null_node));
    switch (effect_facts.export_effects.lookup("direct")) {
        .callable => |row| try testing.expect(row.recursive),
        .data, .blocked => return error.CallableExportExpected,
    }
}

test "effect facts refuse an unrequested contract projection" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function handler() { return 1; }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var effects = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer effects.deinit(allocator);

    try testing.expectError(error.ContractProjectionUnrequested, effects.requireContract());
}

test "completed contract facts retain selected handler identity" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function handler() { return 1; }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const program = view.getBlock(root) orelse return error.ProgramExpected;
    const declaration_node = view.getListIndex(program.stmts_start, 0);
    const declaration = view.getVarDecl(declaration_node) orelse return error.HandlerExpected;
    const handler = declaration.init;

    var module_facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer module_facts.deinit();
    var effects = try buildEffectFacts(allocator, view, &atoms, root, .{
        .module_facts = &module_facts,
        .contract_projection = .{ .complete = .{ .selected_handler = handler } },
    });
    defer effects.deinit(allocator);

    const contract = try effects.requireContract();
    try testing.expectEqual(handler, contract.selected_handler.?);
    try testing.expect(contract.first_handler_index != null);
    try testing.expectEqual(effects.all().len, contract.handler_reachable.len);
    try testing.expect(contract.handler_reachable[contract.first_handler_index.?]);
}

test "completed no-handler facts remain distinct from an unrequested projection" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\import { cacheGet, cacheSet } from "zttp:cache";
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var module_facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer module_facts.deinit();
    var effects = try buildEffectFacts(allocator, view, &atoms, root, .{
        .module_facts = &module_facts,
        .contract_projection = .{ .complete = .{ .selected_handler = null } },
    });
    defer effects.deinit(allocator);

    const contract = try effects.requireContract();
    try testing.expect(contract.selected_handler == null);
    try testing.expect(contract.first_handler_index == null);
    try testing.expectEqual(@as(usize, 0), contract.handler_reachable.len);
    try testing.expect(contract.summary.has_any_call);
    try testing.expect(contract.summary.has_cache_read);
    try testing.expectEqual(module_binding.EffectClass.write, contract.summary.io);
}

test "an export clone outlives its effect facts" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "export function visible() { return 1; }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var cloned = blk: {
        var effects = try buildEffectFacts(allocator, view, &atoms, root, .{});
        defer effects.deinit(allocator);
        break :blk try effects.export_effects.clone(allocator);
    };
    defer cloned.deinit(allocator);

    switch (cloned.lookup("visible")) {
        .callable => {},
        .data, .blocked => return error.CallableExportExpected,
    }
    try testing.expectEqualStrings("visible", cloned.entries[0].name);
}

test "effect facts close every allocation failure" {
    const Projection = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var atoms = atom_table.AtomTable.init(allocator);
            defer atoms.deinit();
            var parser = try JsParser.initAdmission(allocator, allocator,
                \\export function first() { return second(); }
                \\function second() { return second(); }
                \\function handler() { return first(); }
            , .compile);
            parser.setAtomTable(&atoms);
            defer parser.deinit();
            const root = try parser.parse();
            const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
            const program = view.getBlock(root) orelse return error.ProgramExpected;
            const declaration_node = view.getListIndex(
                program.stmts_start,
                @intCast(program.stmts_count - 1),
            );
            const declaration = view.getVarDecl(declaration_node) orelse
                return error.HandlerExpected;
            var module_facts = try module_facts_mod.ModuleFacts.build(
                allocator,
                view,
                &atoms,
                null,
            );
            defer module_facts.deinit();
            var effect_facts = try buildEffectFacts(allocator, view, &atoms, root, .{
                .module_facts = &module_facts,
                .contract_projection = .{ .complete = .{
                    .selected_handler = declaration.init,
                } },
            });
            defer effect_facts.deinit(allocator);
            const contract = try effect_facts.requireContract();
            if (contract.handler_reachable.len == 0) return error.HandlerReachabilityExpected;
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Projection.run, .{});
}

test "export clone closes every allocation failure" {
    const Projection = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var atoms = atom_table.AtomTable.init(allocator);
            defer atoms.deinit();
            var parser = try JsParser.initAdmission(allocator, allocator,
                \\export function first() { return second(); }
                \\export function second() { return 2; }
            , .compile);
            parser.setAtomTable(&atoms);
            defer parser.deinit();
            const root = try parser.parse();
            const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
            var effect_facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
            defer effect_facts.deinit(allocator);
            var cloned = try effect_facts.export_effects.clone(allocator);
            defer cloned.deinit(allocator);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Projection.run, .{});
}

test "leaf pure function has empty effect row" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function clean(s) { return s; }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const row = analyzer.lookup("clean") orelse return error.FunctionNotFound;
    try testing.expect(row.pure);
    try testing.expect(row.deterministic);
    try testing.expect(!row.recursive);
    try testing.expect(!row.has_egress);
}

test "Date.now marks the enclosing function non-deterministic" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function nowSeconds() { return Date.now(); }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const row = analyzer.lookup("nowSeconds") orelse return error.FunctionNotFound;
    try testing.expect(!row.deterministic);
    try testing.expect(!row.pure);
}

test "transitive non-determinism flows through callers" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\function inner() { return Date.now(); }
        \\function outer() { return inner(); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const outer = analyzer.lookup("outer") orelse return error.FunctionNotFound;
    try testing.expect(!outer.deterministic);
    try testing.expect(!outer.pure);
}

test "a call chain too deep to converge marks every row a lower bound" {
    // `propagate` is a monotone join run to a fixed point, bounded by
    // `max_iterations`. It must not fall out of that loop silently, leaving
    // rows mid-propagation: an effect that had not yet climbed to a caller is
    // simply absent from the caller's row, and absent reads as "does not have
    // it". Every capsule property is read off these fields, so the silence
    // surfaced as a pass rather than as a failure.
    //
    // Twenty functions, declared caller-first, so each iteration lifts the
    // effect exactly one hop and sixteen iterations cannot cross twenty. `f1`
    // transitively reaches `Date.now`, so answering `deterministic` for it
    // would be wrong; the row must instead refuse to be read.
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\function f1() { return f2(); }
        \\function f2() { return f3(); }
        \\function f3() { return f4(); }
        \\function f4() { return f5(); }
        \\function f5() { return f6(); }
        \\function f6() { return f7(); }
        \\function f7() { return f8(); }
        \\function f8() { return f9(); }
        \\function f9() { return f10(); }
        \\function f10() { return f11(); }
        \\function f11() { return f12(); }
        \\function f12() { return f13(); }
        \\function f13() { return f14(); }
        \\function f14() { return f15(); }
        \\function f15() { return f16(); }
        \\function f16() { return f17(); }
        \\function f17() { return f18(); }
        \\function f18() { return f19(); }
        \\function f19() { return f20(); }
        \\function f20() { return Date.now(); }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const f1 = analyzer.lookup("f1") orelse return error.FunctionNotFound;
    // The claim is the marker, not "f1 differs from f20": a run in which the
    // chain converged after all would also show a difference, and would be
    // fine. What must never happen is an unconverged row answering a property.
    try testing.expect(f1.lower_bound);

    // And the deepest function, which needed no propagation at all, still
    // carries the effect it reads directly.
    const f20 = analyzer.lookup("f20") orelse return error.FunctionNotFound;
    try testing.expect(!f20.deterministic);
}

test "self-recursive function is flagged" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function loop(n) { return loop(n); }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const row = analyzer.lookup("loop") orelse return error.FunctionNotFound;
    try testing.expect(row.recursive);
}

test "mutual recursion is flagged for both participants" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\function a(n) { return b(n); }
        \\function b(n) { return a(n); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const a_row = analyzer.lookup("a") orelse return error.FunctionNotFound;
    const b_row = analyzer.lookup("b") orelse return error.FunctionNotFound;
    try testing.expect(a_row.recursive);
    try testing.expect(b_row.recursive);
}

test "Math.random marks function non-deterministic" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "function pick() { return Math.random(); }", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const row = analyzer.lookup("pick") orelse return error.FunctionNotFound;
    try testing.expect(!row.deterministic);
}

test "pure helper next to non-deterministic helper stays pure" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\function clean(s) { return s; }
        \\function rnd() { return Math.random(); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const clean = analyzer.lookup("clean") orelse return error.FunctionNotFound;
    const rnd = analyzer.lookup("rnd") orelse return error.FunctionNotFound;
    try testing.expect(clean.deterministic);
    try testing.expect(clean.pure);
    try testing.expect(!rnd.deterministic);
}

test "calling a write-classified import marks the function as writing" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { cacheSet } from "zttp:cache";
        \\function store(k) { return cacheSet("ns", k, "v"); }
        \\function clean(s) { return s; }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const store = analyzer.lookup("store") orelse return error.FunctionNotFound;
    const clean = analyzer.lookup("clean") orelse return error.FunctionNotFound;
    try testing.expect(store.writes);
    try testing.expect(!store.readOnly());
    try testing.expect(!clean.writes);
    try testing.expect(clean.readOnly());
}

test "a write-classified import handed to a callback slot marks the function as writing" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { cacheSet } from "zttp:cache";
        \\function store(items) { return items.forEach(cacheSet); }
        \\function clean(items) { return items.map(String); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const store = analyzer.lookup("store") orelse return error.FunctionNotFound;
    const clean = analyzer.lookup("clean") orelse return error.FunctionNotFound;
    try testing.expect(store.writes);
    try testing.expect(!store.readOnly());
    try testing.expect(!clean.writes);
    try testing.expect(clean.readOnly());
}

test "write effect propagates transitively to callers" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { cacheSet } from "zttp:cache";
        \\function inner(k) { return cacheSet("ns", k, "v"); }
        \\function outer(k) { return inner(k); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const outer = analyzer.lookup("outer") orelse return error.FunctionNotFound;
    try testing.expect(outer.writes);
}

test "router dispatch joins deterministic effect rows" {
    const direct = try analyzeHandlerRow(
        \\function handler(req) {
        \\  return Response.json({ now: Date.now() });
        \\}
    );
    const routed = try analyzeHandlerRow(
        \\import { routerMatch } from "zttp:router";
        \\function clock(req) { return Response.json({ now: Date.now() }); }
        \\const routes = { "GET /clock": clock };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    );

    try testing.expect(!direct.deterministic);
    try testing.expect(!routed.deterministic);
}

test "router dispatch joins read only effect rows" {
    const direct = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req) {
        \\  cacheSet("routes", "key", "value");
        \\  return Response.text("ok");
        \\}
    );
    const routed = try analyzeHandlerRow(
        \\import { routerMatch } from "zttp:router";
        \\import { cacheSet } from "zttp:cache";
        \\function write(req) {
        \\  cacheSet("routes", "key", "value");
        \\  return Response.text("ok");
        \\}
        \\const routes = { "POST /write": write };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    );

    try testing.expect(!direct.readOnly());
    try testing.expect(!routed.readOnly());
}

test "router dispatch adds route effects to the dispatching function" {
    const row = try analyzeNamedRow(
        \\import { routerMatch } from "zttp:router";
        \\import { cacheSet } from "zttp:cache";
        \\function write(req) {
        \\  cacheSet("routes", "key", "value");
        \\  return Response.text("ok");
        \\}
        \\const routes = { "POST /write": write };
        \\function dispatch(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
        \\function handler(req) { return Response.text("ok"); }
    , "dispatch");

    try testing.expect(!row.readOnly());
}

test "router roots contribute even when the handler does not dispatch" {
    const row = try analyzeHandlerRow(
        \\import { routerMatch } from "zttp:router";
        \\import { cacheSet } from "zttp:cache";
        \\function write(req) {
        \\  cacheSet("routes", "key", "value");
        \\  return Response.text("ok");
        \\}
        \\const routes = { "POST /write": write };
        \\function handler(req) {
        \\  routerMatch(routes, req);
        \\  return Response.text("ok");
        \\}
    );

    try testing.expect(!row.readOnly());
}

test "clean router dispatch keeps effect properties" {
    const row = try analyzeHandlerRow(
        \\import { routerMatch } from "zttp:router";
        \\function clean(req) { return Response.text("ok"); }
        \\const routes = { "GET /clean": clean };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    );

    try testing.expect(row.deterministic);
    try testing.expect(row.readOnly());
    try testing.expect(!row.lower_bound);
}

test "unresolved router dispatch leaves the effect row a lower bound" {
    const row = try analyzeHandlerRow(
        \\import { routerMatch } from "zttp:router";
        \\function clean(req) { return Response.text("ok"); }
        \\function handler(req) {
        \\  const routes = { "GET /clean": clean };
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    );

    try testing.expect(row.lower_bound);
}

test "partner write-classified import marks function and callers as writing" {
    const allocator = testing.allocator;

    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stripe",
        \\  "exports": [
        \\    { "name": "chargeCard", "effect": "write", "returns": "result" }
        \\  ]
        \\}
    ;
    var manifest = try module_manifest.parse(allocator, manifest_json);

    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    registry.register(manifest) catch |err| {
        manifest.deinit(allocator);
        return err;
    };

    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { chargeCard } from "zttp-ext:stripe";
        \\function charge(tok) { return chargeCard(tok); }
        \\function wrapper(tok) { return charge(tok); }
        \\function clean(tok) { return tok; }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.initWithManifestRegistry(allocator, view, &atoms, &registry);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const charge = analyzer.lookup("charge") orelse return error.FunctionNotFound;
    const wrapper = analyzer.lookup("wrapper") orelse return error.FunctionNotFound;
    const clean = analyzer.lookup("clean") orelse return error.FunctionNotFound;

    try testing.expect(charge.writes);
    try testing.expect(!charge.readOnly());
    try testing.expect(wrapper.writes);
    try testing.expect(!wrapper.readOnly());
    try testing.expect(!clean.writes);
    try testing.expect(clean.readOnly());
}

test "a tightened export carries only what it reaches" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `zttp:auth` declares crypto + clock at module level. `parseBearer` splits
    // a header string and reaches neither, so charging it both made every
    // ceiling over a bearer-parsing helper wrong on its face - the concrete
    // case D2 2 names. `jwtVerify` genuinely reaches both and must keep them.
    const source =
        \\import { parseBearer, jwtVerify } from "zttp:auth";
        \\function readToken(h) { return parseBearer(h); }
        \\function checkToken(t, s) { return jwtVerify(t, s); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const read_token = analyzer.lookup("readToken") orelse return error.FunctionNotFound;
    try testing.expectEqual(@as(usize, 0), read_token.capabilities.count());

    const check_token = analyzer.lookup("checkToken") orelse return error.FunctionNotFound;
    try testing.expect(check_token.capabilities.contains(.crypto));
    try testing.expect(check_token.capabilities.contains(.clock));
}

test "uuid does not reach the clock, ulid does" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `zttp:id` declares clock + random. Only `ulid` reads the clock, for its
    // timestamp prefix; a v4 uuid carries no timestamp. A deterministic handler
    // that mints uuids should not have to declare a clock it never reads.
    const source =
        \\import { uuid, ulid } from "zttp:id";
        \\function mintUuid() { return uuid(); }
        \\function mintUlid() { return ulid(); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const mint_uuid = analyzer.lookup("mintUuid") orelse return error.FunctionNotFound;
    try testing.expect(mint_uuid.capabilities.contains(.random));
    try testing.expect(!mint_uuid.capabilities.contains(.clock));

    const mint_ulid = analyzer.lookup("mintUlid") orelse return error.FunctionNotFound;
    try testing.expect(mint_ulid.capabilities.contains(.random));
    try testing.expect(mint_ulid.capabilities.contains(.clock));
}

test "a cache delete does not reach the clock, a get does" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `zttp:cache` declares clock + policy_check. The clock is there to decide
    // expiry: `cacheGet` evaluates it, `cacheDelete` unlinks by key and
    // `CacheStore.delete` takes no `now_s` at all. Charging a delete for a
    // clock read makes a handler that only evicts look non-deterministic.
    const source =
        \\import { cacheGet, cacheDelete } from "zttp:cache";
        \\function evict(ns, k) { return cacheDelete(ns, k); }
        \\function lookup(ns, k) { return cacheGet(ns, k); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const evict_fn = analyzer.lookup("evict") orelse return error.FunctionNotFound;
    try testing.expect(evict_fn.capabilities.contains(.policy_check));
    try testing.expect(!evict_fn.capabilities.contains(.clock));

    const lookup_fn = analyzer.lookup("lookup") orelse return error.FunctionNotFound;
    try testing.expect(lookup_fn.capabilities.contains(.clock));
}

test "base64 does not reach crypto, sha256 does" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `zttp:crypto` declares `.crypto` for the whole module, but base64 is a
    // transport encoding: both impls are `std.base64` over the module allocator
    // and reach no gated helper. Charging them `.crypto` made a handler that
    // only encodes a payload declare a cryptographic capability it never uses.
    const source =
        \\import { base64Encode, sha256 } from "zttp:crypto";
        \\function encode(s) { return base64Encode(s); }
        \\function digest(s) { return sha256(s); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const encode_fn = analyzer.lookup("encode") orelse return error.FunctionNotFound;
    try testing.expectEqual(@as(usize, 0), encode_fn.capabilities.count());

    const digest_fn = analyzer.lookup("digest") orelse return error.FunctionNotFound;
    try testing.expect(digest_fn.capabilities.contains(.crypto));
}

test "a discarded write-effect clock read does not demote determinism" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `logInfo` reads the clock for its timestamp, which reaches stderr and
    // stops. The response is identical across runs, so the handler stays
    // deterministic. Demoting it would be a false negative on the Spec surface:
    // an author could not declare `deterministic` on a handler that merely
    // logs.
    const source =
        \\import { logInfo } from "zttp:log";
        \\function handler(req) {
        \\  logInfo("served", {});
        \\  return Response.json({ ok: true });
        \\}
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const h = analyzer.lookup("handler") orelse return error.FunctionNotFound;
    try testing.expect(h.deterministic);
    // The write still counts: `read_only` and `retry_safe` are unaffected by
    // this rule, which is why `idempotent` does not come back with it.
    try testing.expect(h.writes);
}

test "a bound write-effect result still demotes determinism" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // Same call, but its result is bound and returned, so the clock-derived
    // value can reach the response. The exemption turns on the value being
    // thrown away, not on the callee being a logger.
    const source =
        \\import { logInfo } from "zttp:log";
        \\function handler(req) {
        \\  const r = logInfo("served", {});
        \\  return Response.json({ r: r });
        \\}
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const h = analyzer.lookup("handler") orelse return error.FunctionNotFound;
    try testing.expect(!h.deterministic);
}

test "a clock read after a discarded log call still demotes determinism" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // The discarded `logInfo` puts `.clock` in the row without demoting it.
    // A later call that reaches the clock then adds no new capability, so a
    // test on the newly added set saw nothing and the handler stayed
    // deterministic. The test must be on what the callee itself reaches.
    const source =
        \\import { logInfo } from "zttp:log";
        \\import { jwtVerify } from "zttp:auth";
        \\function direct(t, s) {
        \\  logInfo("served", {});
        \\  return jwtVerify(t, s);
        \\}
        \\function callback(items) {
        \\  logInfo("served", {});
        \\  return items.map(jwtVerify);
        \\}
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const direct = analyzer.lookup("direct") orelse return error.FunctionNotFound;
    try testing.expect(!direct.deterministic);
    const callback = analyzer.lookup("callback") orelse return error.FunctionNotFound;
    try testing.expect(!callback.deterministic);
}

test "a read-effect clock or random call still demotes determinism" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `uuid()` is read-effect and its value is the answer, so the exemption
    // must not reach it. This is the false proof the rule exists to stop.
    const source =
        \\import { uuid } from "zttp:id";
        \\function handler(req) { return Response.json({ id: uuid() }); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const h = analyzer.lookup("handler") orelse return error.FunctionNotFound;
    try testing.expect(!h.deterministic);
}

test "an export with no declared set inherits its module's" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `zttp:env` declares env + policy_check at module level and its one export
    // declares nothing, so the export inherits both. This is the migration
    // default: an untightened binding behaves exactly as it did before
    // per-export capabilities existed.
    const source =
        \\import { env } from "zttp:env";
        \\function region() { return env("REGION"); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const region = analyzer.lookup("region") orelse return error.FunctionNotFound;
    try testing.expect(region.capabilities.contains(.env));
    try testing.expect(region.capabilities.contains(.policy_check));
}

test "a partner module's declared capabilities reach the caller's row" {
    const allocator = testing.allocator;

    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stripe",
        \\  "requiredCapabilities": ["network", "clock"],
        \\  "exports": [
        \\    { "name": "chargeCard", "effect": "write", "returns": "result" }
        \\  ]
        \\}
    ;
    var manifest = try module_manifest.parse(allocator, manifest_json);

    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    registry.register(manifest) catch |err| {
        manifest.deinit(allocator);
        return err;
    };

    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { chargeCard } from "zttp-ext:stripe";
        \\function charge(tok) { return chargeCard(tok); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.initWithManifestRegistry(allocator, view, &atoms, &registry);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    // Before this, the union was guarded by the built-in table alone, so a
    // partner call carried no capability at all and no ceiling or budget
    // could ever bound it.
    const charge = analyzer.lookup("charge") orelse return error.FunctionNotFound;
    try testing.expect(charge.capabilities.contains(.network));
    try testing.expect(charge.capabilities.contains(.clock));
    try testing.expect(!charge.capabilities.contains(.random));
}

test "a module neither registry resolves fails closed with every capability" {
    const allocator = testing.allocator;

    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { thing } from "zttp-ext:unregistered";
        \\function use(x) { return thing(x); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const use = analyzer.lookup("use") orelse return error.FunctionNotFound;
    try testing.expectEqual(
        CapabilitySet.full.count(),
        use.capabilities.count(),
    );
}

test "a named helper passed as a callback reaches the caller's row" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `fmt` is called by `map`, but never through a call node this walk sees:
    // the callee is `items.map` and `fmt` is only an argument. Without the
    // argument-site edge, `fmt`'s capabilities stayed out of `render`'s row
    // entirely and any ceiling on `render` was checked against a set missing
    // them.
    const source =
        \\import { env } from "zttp:env";
        \\function fmt(x) { return env("PREFIX") + x; }
        \\function render(items) { return items.map(fmt); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const fmt = analyzer.lookup("fmt") orelse return error.FunctionNotFound;
    const render = analyzer.lookup("render") orelse return error.FunctionNotFound;
    try testing.expect(fmt.capabilities.contains(.env));
    try testing.expect(render.capabilities.contains(.env));
}

test "a Result combinator's row is the join of its callback's" {
    // Spec 6.1 makes the `zttp:result` combinators effect-row polymorphic: the
    // callback MAY be effectful, and the call's row is the join of the
    // callback's and its operands'. `mapResult` declares `.none` and reaches
    // nothing itself, so the join is entirely this walk's answer - nothing
    // declares it, and nothing but a test would notice if it stopped holding.
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { env } from "zttp:env";
        \\import { ok, mapResult } from "zttp:result";
        \\function inline_cb(r) { return mapResult(r, (x) => env("PREFIX") + x); }
        \\function named_cb(x) { return env("PREFIX") + x; }
        \\function via_named(r) { return mapResult(r, named_cb); }
        \\function pure_cb(r) { return mapResult(r, (x) => x + 1); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const inline_cb = analyzer.lookup("inline_cb") orelse return error.FunctionNotFound;
    const via_named = analyzer.lookup("via_named") orelse return error.FunctionNotFound;
    const pure_cb = analyzer.lookup("pure_cb") orelse return error.FunctionNotFound;
    try testing.expect(inline_cb.capabilities.contains(.env));
    try testing.expect(via_named.capabilities.contains(.env));
    // The other half of polymorphic: a pure callback leaves the row empty. A
    // combinator that always contributed its callback's worst case would pass
    // the two assertions above and fail this one.
    try testing.expect(!pure_cb.capabilities.contains(.env));
}

test "a call through a function-typed parameter marks the row a lower bound" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `f` is a parameter, so its body is invisible here. Leaving the row
    // untouched claimed the callee reaches nothing, which is an
    // under-approximation stated as a proof.
    const source =
        \\function apply(f, n) { return f(n); }
        \\function direct(n) { return n + 1; }
        \\function callsDirect(n) { return direct(n); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const apply = analyzer.lookup("apply") orelse return error.FunctionNotFound;
    try testing.expect(apply.lower_bound);

    // A call this can resolve is not a lower bound, in either direction.
    const direct = analyzer.lookup("direct") orelse return error.FunctionNotFound;
    const calls_direct = analyzer.lookup("callsDirect") orelse return error.FunctionNotFound;
    try testing.expect(!direct.lower_bound);
    try testing.expect(!calls_direct.lower_bound);
}

test "an effectful arm contributes its effect to the row" {
    // Spec 5.5 admits effectful arm expressions and calls `match` the
    // idiomatic effectful selection form. Every arm is walked into the same
    // row, so a call in the second arm is not lost because the first arm is
    // pure - taking the first arm's row would report a pure function.
    const source =
        \\import { match } from "zttp:core";
        \\import { logInfo } from "zttp:log";
        \\function choose(tag) {
        \\  return match(tag)
        \\    .with("quiet", () => 0)
        \\    .with("loud", () => logInfo("hi"))
        \\    .exhaustive();
        \\}
    ;
    const choose = try analyzeNamedRow(source, "choose");
    try testing.expect(!choose.pure);
}

test "a match whose arms are all pure keeps a pure row" {
    // The control: without it the test above passes for a checker that calls
    // every match impure.
    const source =
        \\import { match } from "zttp:core";
        \\function choose(tag) {
        \\  return match(tag)
        \\    .with("quiet", () => 0)
        \\    .with("loud", () => 1)
        \\    .exhaustive();
        \\}
    ;
    const choose = try analyzeNamedRow(source, "choose");
    try testing.expect(choose.pure);
}

test "a lower bound propagates to callers" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\function apply(f, n) { return f(n); }
        \\function outer(n) { return apply(direct, n); }
        \\function direct(n) { return n + 1; }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const outer = analyzer.lookup("outer") orelse return error.FunctionNotFound;
    try testing.expect(outer.lower_bound);
}

test "a hole does not make the enclosing row a lower bound" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // A hole is a known unknown: the compiler put it there. If it marked the
    // row a lower bound, no ceiling could discharge and the promise that the
    // rest of the program still verifies would be empty.
    const source = "function pending(x) { return hole(); }";
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const pending = analyzer.lookup("pending") orelse return error.FunctionNotFound;
    try testing.expect(!pending.lower_bound);
}

test "a call to a runtime-provided global is not a lower bound" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    // `range` and `renderToString` are provided by the runtime and reach no
    // capability. Marking them would turn every JSX handler into a lower
    // bound and drown the signal that the flag exists to carry.
    const source = "function rows(n) { return range(n); }";
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);

    const rows = analyzer.lookup("rows") orelse return error.FunctionNotFound;
    try testing.expect(!rows.lower_bound);
}

test "empty program is a no-op" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, "", .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    try testing.expectEqual(@as(usize, 0), analyzer.all().len);
}

test "a local whose slot equals an import's atom slot is not that import" {
    // `length` is a predefined atom whose index equals the slot of the fifth
    // local in a function body, because module bindings carry their atom as
    // slot while function locals restart at zero. Looking up `imports` by slot
    // alone resolved the local `f` (holding `cacheSet`) to `parseBearer`, and
    // that import is pure, so the call returned before it could set
    // `lower_bound`. Renaming the import made the same handler refused.
    const row = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\import { parseBearer as length } from "zttp:auth";
        \\function handler(a, b, c, d) {
        \\  const f = cacheSet;
        \\  f("ns", "k", "v", 10);
        \\  return 1;
        \\}
    );
    try testing.expect(row.lower_bound);
}

test "the slot filter keeps module bindings reached from a nested closure and from before their declaration" {
    // A closure that names a module import is `.global`, not `.upvalue`, and a
    // call to a function declared further down is `.undeclared_global`. Both
    // must still resolve, or the kind filter trades one fail-open for another.
    const closure = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function handler(items) {
        \\  return items.map((x) => cacheSet("ns", x, "v", 10));
        \\}
    );
    try testing.expect(closure.writes);
    try testing.expect(!closure.lower_bound);

    const forward = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function handler(k) { return later(k); }
        \\function later(k) { return cacheSet("ns", k, "v", 10); }
    );
    try testing.expect(forward.writes);
    try testing.expect(!forward.lower_bound);
}

test "a closure declared in a body is charged to that body" {
    // P4. `walkBaseStmt` skipped a function-valued `const` and a nested
    // function declaration, and `collectFunctionsIn` reads top-level
    // statements only, so no unit ever held the closure's write. The closure
    // was then passed as a value, a path that charges nothing, and the handler
    // proved `read_only`. A function value created in a body is charged to
    // that body where it is created, as an inline callback already is.
    const arrow = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function id(g) { return g; }
        \\function handler(items) {
        \\  const w = id((k) => { cacheSet("ns", k, "v", 10); return 1; });
        \\  items.forEach(w);
        \\  return 1;
        \\}
    );
    try testing.expect(arrow.writes);
    try testing.expect(!arrow.readOnly());

    // A call to a body-local closure stays an unresolved callee, and its
    // body's write is now in the row as well.
    const called = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function id(g) { return g; }
        \\function handler(k) {
        \\  const w = id((x) => { cacheSet("ns", x, "v", 10); return 1; });
        \\  return w(k);
        \\}
    );
    try testing.expect(called.lower_bound);
    try testing.expect(called.writes);

    // Control: a pure local closure charges nothing.
    const pure = try analyzeHandlerRow(
        \\function id(g) { return g; }
        \\function handler(items) {
        \\  const w = id((k) => k + 1);
        \\  return items.map(w);
        \\}
    );
    try testing.expect(pure.readOnly());
    try testing.expect(pure.deterministic);
}

test "an import bound to a local and passed as a value is charged where it is referenced" {
    // P1. `const f = cacheSet; items.forEach(f)`: the argument is a local, so
    // neither the call-site lookup nor the argument special case saw an
    // import. The reference in the initializer is the point at which the
    // function value is created, and that is where it is charged.
    const row = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function handler(items) {
        \\  const f = cacheSet;
        \\  items.forEach(f);
        \\  return 1;
        \\}
    );
    try testing.expect(row.writes);
    try testing.expect(!row.readOnly());
}

test "a user function reached through an object member or a local alias is charged" {
    // P2 and P3. A value reference to `w` creates an edge to `w`, so `w`'s row
    // reaches the owner however the value is called later.
    const member = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function w(k) { cacheSet("ns", k, "v", 10); return 1; }
        \\function handler(req) {
        \\  const o = { f: w };
        \\  return o.f("k");
        \\}
    );
    try testing.expect(member.writes);
    try testing.expect(!member.readOnly());

    const alias = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function w(k) { cacheSet("ns", k, "v", 10); return 1; }
        \\function handler(items) {
        \\  const g = w;
        \\  items.forEach(g);
        \\  return 1;
        \\}
    );
    try testing.expect(alias.writes);
    try testing.expect(!alias.readOnly());

    const indexed = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function w(k) { cacheSet("ns", k, "v", 10); return 1; }
        \\function handler(req) {
        \\  return [w][0]("k");
        \\}
    );
    try testing.expect(indexed.writes);
    try testing.expect(!indexed.readOnly());
}

test "a clock or egress export referenced as a value demotes the matching property" {
    const clock = try analyzeHandlerRow(
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(items) {
        \\  const f = jwtVerify;
        \\  return items.map(f);
        \\}
    );
    try testing.expect(!clock.deterministic);

    const egress = try analyzeHandlerRow(
        \\import { fetchSync } from "zttp:fetch";
        \\function handler(items) {
        \\  const f = fetchSync;
        \\  return items.map(f);
        \\}
    );
    try testing.expect(egress.has_egress);
    try testing.expect(!egress.readOnly());

    // The sink exemption is unchanged: a discarded log call with no other
    // clock read stays deterministic and still writes.
    const sunk = try analyzeHandlerRow(
        \\import { logInfo } from "zttp:log";
        \\function handler(req) {
        \\  logInfo("served", {});
        \\  return 1;
        \\}
    );
    try testing.expect(sunk.deterministic);
    try testing.expect(sunk.writes);
}

test "referencing a pure function or a runtime global as a value keeps the row read only" {
    const row = try analyzeHandlerRow(
        \\function fmt(x) { return x + 1; }
        \\function handler(items, s) {
        \\  const g = fmt;
        \\  const a = items.map(String);
        \\  const b = items.map(g);
        \\  return s.toUpperCase();
        \\}
    );
    try testing.expect(row.readOnly());
    try testing.expect(row.deterministic);
    try testing.expect(!row.lower_bound);
}

test "a value reference does not create recursion but a callback call still does" {
    // R3. A reference to a function is not a call. Two functions that only
    // hold each other as values are not recursive, and `total` must not be
    // refused for them. A callback hand-off is a call edge, so recursion
    // through `xs.map(b)` is still found.
    const a_value = try analyzeNamedRow(
        \\function a() { const t = [b]; return t; }
        \\function b() { const u = [a]; return u; }
    , "a");
    try testing.expect(!a_value.recursive);

    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\function a(xs) { return xs.map(b); }
        \\function b(x) { return a([x]); }
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    const a_row = analyzer.lookup("a") orelse return error.FunctionNotFound;
    const b_row = analyzer.lookup("b") orelse return error.FunctionNotFound;
    try testing.expect(a_row.recursive);
    try testing.expect(b_row.recursive);

    // The value edge is visible to a reachability walk, the call edge is not
    // widened by it.
    var vparser = try JsParser.initAdmission(allocator, allocator,
        \\function w() { return 1; }
        \\function handler() { const t = [w]; return t; }
    , .compile);
    vparser.setAtomTable(&atoms);
    defer vparser.deinit();
    const vroot = try vparser.parse();
    const vview = IrView.fromIRStore(&vparser.nodes, &vparser.constants);
    var vanalyzer = Analyzer.init(allocator, vview, &atoms);
    defer vanalyzer.deinit();
    try vanalyzer.analyze(vroot);
    var handler_idx: usize = 0;
    for (vanalyzer.all(), 0..) |fe, i| {
        if (std.mem.eql(u8, fe.name, "handler")) handler_idx = i;
    }
    try testing.expectEqual(@as(usize, 0), vanalyzer.calleesOf(handler_idx).len);
    try testing.expectEqual(@as(usize, 1), vanalyzer.valueRefsOf(handler_idx).len);
}

test "a module-level object holding a writing function charges every reference to it" {
    // The module-scope pass. `ops` holds `w`, and nothing in the handler names
    // `w`: the handler reaches it through `ops` as a member receiver, as an
    // argument, and through a second module alias. Each reference to a
    // function-holding module binding charges the functions it holds.
    const prelude =
        \\import { cacheSet } from "zttp:cache";
        \\function w(k) { cacheSet("ns", k, "v", 10); return 1; }
        \\const ops = { save: w };
        \\const ops2 = ops;
        \\function helper(o) { return 1; }
        \\
    ;
    const bodies = [_][]const u8{
        "function handler(req) { return ops.save(\"k\"); }",
        "function handler(req) { return helper(ops); }",
        "function handler(req) { return ops2.save(\"k\"); }",
    };
    inline for (bodies) |body| {
        const row = try analyzeHandlerRow(prelude ++ body);
        try testing.expect(row.writes);
        try testing.expect(!row.readOnly());
    }
}

test "a closure inside a module-level initializer is charged for its own calls" {
    // R2. The initializer's closure calls `cacheSet` in callee position, so a
    // value-reference rule alone would miss it. The module-scope pass walks
    // the initializer like a function body.
    const row = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function id(g) { return g; }
        \\const ops = { save: id((k) => { cacheSet("ns", k, "v", 10); return 1; }) };
        \\function handler(req) { return ops.save("k"); }
    );
    try testing.expect(row.writes);
    try testing.expect(!row.readOnly());

    // An exported binding is a module binding too.
    const exported = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function id(g) { return g; }
        \\export const ops = { save: id((k) => { cacheSet("ns", k, "v", 10); return 1; }) };
        \\function handler(req) { return ops.save("k"); }
    );
    try testing.expect(exported.writes);
}

test "a module-level alias of an import is charged when it is called or passed" {
    const called = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\const save = cacheSet;
        \\function handler(req) { return save("ns", "k", "v", 10); }
    );
    try testing.expect(called.writes);
    // The call goes through a value, so the row is still a lower bound.
    try testing.expect(called.lower_bound);

    const passed = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\const save = cacheSet;
        \\function handler(items) { items.forEach(save); return 1; }
    );
    try testing.expect(passed.writes);
}

test "a module binding declared after the function that references it still charges" {
    // `later` is declared below `handler` and below the closure in `early`.
    // The pass registers every binding before it walks any initializer, so
    // neither order hides the write.
    const row = try analyzeHandlerRow(
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req) { return early.go("k"); }
        \\function goLater(k) { return later.save(k); }
        \\const early = { go: goLater };
        \\function saveLater(k) { cacheSet("ns", k, "v", 10); return 1; }
        \\const later = { save: saveLater };
    );
    try testing.expect(row.writes);
}

test "module data and pure module-held functions keep the row read only" {
    const row = try analyzeHandlerRow(
        \\const cfg = { limit: 10, names: ["a", "b"] };
        \\function fmt(x) { return x + 1; }
        \\function same(x) { return x; }
        \\const table = { f: fmt, g: same };
        \\function handler(req) {
        \\  const n = cfg.limit;
        \\  return table.f(n);
        \\}
    );
    try testing.expect(row.readOnly());
    try testing.expect(row.deterministic);
}

test "a route function that references the route table is not recursive" {
    // R3. Both routes read `routes`, and `routes` holds both. That is a value
    // reference, not a call: no recursion, so `total` is not refused for it.
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\function listUsers(req) { return Object.keys(routes); }
        \\function getUser(req) { return Object.keys(routes); }
        \\const routes = [{ path: "/u", run: listUsers }, { path: "/u/1", run: getUser }];
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    const list = analyzer.lookup("listUsers") orelse return error.FunctionNotFound;
    const get = analyzer.lookup("getUser") orelse return error.FunctionNotFound;
    try testing.expect(!list.recursive);
    try testing.expect(!get.recursive);
}

test "a call through a member of a function-holding binding is a lower bound" {
    // R4. Calls through a value-holding receiver reach functions the walk
    // cannot name at the call, so the row cannot claim to have seen
    // everything. Without this, recursion through `ops.a()` leaves no call
    // edge and `total` would be proven for a function that recurses.
    const sources = [_][]const u8{
        // module-level receiver, dotted and computed
        "function w(k) { return k; }\nconst ops = { a: w };\nfunction handler(k) { return ops.a(k); }",
        "function w(k) { return k; }\nconst ops = { a: w };\nfunction handler(k) { return ops[\"a\"](k); }",
        // body-local receiver, directly and from inside a closure
        "function w(k) { return k; }\nfunction handler(k) { const o = { a: w }; return o.a(k); }",
        "function w(k) { return k; }\nfunction handler(xs) { const o = { a: w }; return xs.map((x) => o.a(x)); }",
        // a closure held at module scope that calls through its own binding
        "function viaB(k) { return ops.b(k); }\nfunction idB(k) { return k; }\nconst ops = { a: viaB, b: idB };\nfunction handler(k) { return ops.a(k); }",
        // a callback that returns a function, and a callback that keeps one
        "function w(k) { return k; }\nfunction handler(xs, k) { const fs = xs.map(() => w); return fs.at(k); }",
        "function w(k) { return k; }\nfunction handler(k) { const fs = [w].filter((f) => true); return fs.at(k); }",
        // an alias of a holder
        "function w(k) { return k; }\nconst ops = { a: w };\nconst ops2 = ops;\nfunction handler(k) { return ops2.a(k); }",
    };
    inline for (sources) |source| {
        const row = try analyzeHandlerRow(source);
        try testing.expect(row.lower_bound);
    }
}

test "a member call on a receiver that holds no function stays resolved" {
    const row = try analyzeHandlerRow(
        \\const cfg = { names: ["a", "b"] };
        \\function handler(items, s) {
        \\  const d = { n: 1 };
        \\  const a = s.toUpperCase();
        \\  const b = items.map((x) => x + 1);
        \\  const c = cfg.names.join(",");
        \\  return a + d.n + Object.keys(cfg).length;
        \\}
    );
    try testing.expect(!row.lower_bound);
    try testing.expect(row.readOnly());
}

test "an unknown module's export referenced as a value fails closed" {
    // R9. `zts check` does not refuse a `zttp-ext:` specifier that no registry
    // knows, so the value path sees one. Its capabilities are already every
    // capability; its write and egress classes are unknowable, and guessing
    // none for them is the fail-open `insertModuleCapabilities` already
    // refuses for the capability set.
    const unknown = try analyzeHandlerRow(
        \\import { thing } from "zttp-ext:unregistered";
        \\function handler(items) { items.forEach(thing); return 1; }
    );
    try testing.expect(unknown.writes);
    try testing.expect(unknown.has_egress);
    try testing.expect(!unknown.readOnly());

    // The same export called directly: the call path had the same gap.
    const called = try analyzeHandlerRow(
        \\import { thing } from "zttp-ext:unregistered";
        \\function handler(items) { const r = thing("a"); return 1; }
    );
    try testing.expect(called.writes);
    try testing.expect(called.has_egress);
    try testing.expect(!called.readOnly());

    // Without a supplied result, a sibling's effects remain unknown.
    // A missing summary cannot establish an absence of writes or egress.
    const sibling = try analyzeHandlerRow(
        \\import { normalizeLabel } from "./label.ts";
        \\function handler(items) { const r = normalizeLabel("a"); return items.map(normalizeLabel); }
    );
    try testing.expect(sibling.writes);
    try testing.expect(sibling.has_egress);
    try testing.expect(sibling.lower_bound);

    // Control: a known pure export referenced as a value stays read only.
    const known = try analyzeHandlerRow(
        \\import { parseBearer } from "zttp:auth";
        \\function handler(items) { return items.map(parseBearer); }
    );
    try testing.expect(known.readOnly());
}

test "a local colliding with a pure import keeps a pure closure read only" {
    // Control for the slot filter: the fifth local holds a pure arrow that
    // writes nothing. It is not the import `length`, and the row has nothing
    // to charge for it.
    const row = try analyzeHandlerRow(
        \\import { parseBearer as length } from "zttp:auth";
        \\function id(g) { return g; }
        \\function handler(a, b, c, d) {
        \\  const f = id((x) => x + 1);
        \\  return f(a);
        \\}
    );
    try testing.expect(row.readOnly());
}

// ---------------------------------------------------------------------------
// Function-value escape
// ---------------------------------------------------------------------------

/// Run the analyzer and return the module's escape site, copying nothing:
/// the caller passes the assertion to run while the facts are alive.
fn expectEscape(source: []const u8, expected_name: ?[]const u8) !void {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer facts.deinit(allocator);
    const site = facts.functionValueEscape();
    if (expected_name) |name| {
        const found = site orelse {
            std.debug.print("no escape found in:\n{s}\n", .{source});
            return error.EscapeMissing;
        };
        try testing.expectEqualStrings(name, found.name);
        try testing.expectEqual(FunctionValueEscape.Cause.value, found.cause);
        for (facts.all()) |function| try testing.expect(function.row.function_value_escape);
    } else {
        if (site) |found| {
            std.debug.print("unexpected escape {s} at line {d} in:\n{s}\n", .{ found.name, found.line, source });
            return error.UnexpectedEscape;
        }
        for (facts.all()) |function| try testing.expect(!function.row.function_value_escape);
    }
}

fn expectLoweredImportEscape(source: []const u8, expected_name: ?[]const u8) !void {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const before = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var lowered = false;
    for (0..before.nodeCount()) |raw| {
        const node: NodeIndex = @intCast(raw);
        if (before.getTag(node) != .call) continue;
        const call = before.getCall(node) orelse continue;
        try parser.nodes.lowerCallToTransparent(
            node,
            before.getListIndex(call.args_start, 0),
        );
        lowered = true;
        break;
    }
    try testing.expect(lowered);

    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try buildEffectFacts(allocator, view, &atoms, root, .{});
    defer facts.deinit(allocator);
    const site = facts.functionValueEscape();
    if (expected_name) |name| {
        const found = site orelse return error.EscapeMissing;
        try testing.expectEqualStrings(name, found.name);
    } else {
        try testing.expect(site == null);
    }
}

test "only a validated lowered intrinsic stops being a runtime function value" {
    const intrinsic =
        "import { nominal } from \"zttp\\x3acore\"; function handler() { return nominal(\"x\"); }";
    try expectEscape(intrinsic, "nominal");
    try expectLoweredImportEscape(intrinsic, null);
    try expectLoweredImportEscape(
        "import { nominal } from \"zttp:auth\"; function handler() { return nominal(\"x\"); }",
        "nominal",
    );
}

test "a function value outside the closed positions sets the escape flag" {
    const cases = [_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "down", .source = "function down(n) { const alias = down; return alias(n); }" },
        .{ .name = "down", .source = "function down(n) { const o = { a: down }; return o.a(n); }" },
        .{ .name = "down", .source = "function down(n) { return [down][0](n); }" },
        .{ .name = "down", .source = "function pick() { return down; }\nfunction down(n) { return pick()(n); }" },
        .{ .name = "down", .source = "function apply(f, n) { return f(n); }\nfunction down(n) { return apply(down, n); }" },
        .{ .name = "down", .source = "function down(n) { return [n].reduce((a, x) => a, down)(n); }" },
        .{ .name = "same", .source = "function same(n) { return n; }\nlet slot = same;\nfunction down(n) { return slot(n); }" },
        .{ .name = "an anonymous function", .source = "function apply(f, n) { return f(n); }\nfunction handler(k) { return apply((n) => n, k); }" },
        .{ .name = "down", .source = "function down(n) { for (const f of [down]) { return f(n); } return n; }" },
        // A combinator returns a first argument that is not a Result
        // unchanged, so only its callback slot is closed.
        .{ .name = "down", .source = "import { mapResult } from \"zttp:result\";\nfunction down(n) { return mapResult(down, (x) => x)(n); }" },
    };
    for (cases) |case| try expectEscape(case.source, case.name);
}

test "function values in the closed positions leave the escape flag clear" {
    const cases = [_][]const u8{
        // P0 and P1: a literal bound once, and calls by name.
        "function fmt(x) { return x + 1; }\nfunction handler(k) { return fmt(k); }",
        // P2: a builtin that calls its first argument.
        "function fmt(x) { return x + 1; }\nfunction handler(items) { return items.map(fmt); }",
        "function handler(items) { return items.filter((x) => x > 1).map(String); }",
        // Ordinary handler code.
        "function handler(req, s) { return Response.json({ a: s.trim().toLowerCase(), h: req.headers.get(\"x\") }); }",
        // P2b: the zttp:result combinators call an inline callback.
        "import { mapResult, ok } from \"zttp:result\";\nfunction handler(k) { return mapResult(ok(k), (n) => n * 2); }",
        // P3: a route table only routerMatch reads.
        "import { routerMatch } from \"zttp:router\";\n" ++
            "function getHealth(req) { return Response.text(\"ok\"); }\n" ++
            "const routes = { \"GET /health\": getHealth };\n" ++
            "function handler(req) { const found = routerMatch(routes, req); if (found !== undefined) { return found.handler(req); } return Response.text(\"404\"); }",
    };
    for (cases) |source| try expectEscape(source, null);
}

test "a route table that anything else reads is not a closed position" {
    const shared = "import { routerMatch } from \"zttp:router\";\n" ++
        "function getHealth(req) { return Response.text(\"ok\"); }\n" ++
        "const routes = { \"GET /health\": getHealth };\n";
    // The table is read by something other than routerMatch.
    try expectEscape(shared ++
        "function handler(req) { const n = Object.keys(routes); const found = routerMatch(routes, req); " ++
        "if (found !== undefined) { return found.handler(req); } return Response.text(\"404\"); }", "getHealth");
    // The dispatch is extracted from the match result, so it is unstable.
    try expectEscape(shared ++
        "function handler(req) { const found = routerMatch(routes, req); if (found !== undefined) { " ++
        "const run = found.handler; return run(req); } return Response.text(\"404\"); }", "getHealth");
}

test "a function handed to a call inside its own body is recursive" {
    const row = try analyzeNamedRow("function down(n) { return [n].map(down)[0]; }", "down");
    try testing.expect(row.recursive);
    const ok = try analyzeNamedRow("function fmt(x) { return x; }\nfunction all(xs) { return xs.map(fmt); }", "all");
    try testing.expect(!ok.recursive);
}

test "a function declaration in a body is refused with ZTS071" {
    var atoms = atom_table.AtomTable.init(testing.allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(testing.allocator, testing.allocator,
        \\function handler(req) {
        \\  function g(x) { return g(x); }
        \\  return g(3);
        \\}
    , .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getProjectedErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("ZTS071", diagnostic_catalog.parserCode(errors[0].kind));
    try testing.expectEqual(@as(u32, 2), errors[0].location.line);
    try testing.expectEqual(@as(u32, 3), errors[0].location.column);
}

test "an arrow function bound to a name is refused with ZTS072" {
    var atoms = atom_table.AtomTable.init(testing.allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(testing.allocator, testing.allocator,
        \\function handler(req) {
        \\  const g = (x) => x;
        \\  return g(3);
        \\}
    , .compile);
    defer parser.deinit();
    parser.setAtomTable(&atoms);
    try testing.expectError(error.ParseError, parser.parse());
    const errors = parser.getProjectedErrors();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqualStrings("ZTS072", diagnostic_catalog.parserCode(errors[0].kind));
    try testing.expectEqual(@as(u32, 2), errors[0].location.line);
    try testing.expectEqual(@as(u32, 13), errors[0].location.column);
}

test "a sibling module's escaped function value reaches every function of the importer" {
    // `viaOther` never names `run`, but a value `run` returns can reach it as
    // an argument (`const v = run(1); useIt(v)`), so the whole module escapes.
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { run, other } from "./helper.ts";
        \\function viaRun() { return run(1); }
        \\function viaOther() { return other(1); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer facts.deinit();

    var supplied: [2]ImportedEffect = undefined;
    var count: usize = 0;
    for (facts.imports.items) |rec| {
        if (std.mem.eql(u8, rec.imported_name, "run")) {
            supplied[count] = .{ .slot = rec.slot, .effect = .{ .callable = .{ .function_value_escape = true } } };
            count += 1;
        } else if (std.mem.eql(u8, rec.imported_name, "other")) {
            supplied[count] = .{ .slot = rec.slot, .effect = .{ .callable = .{} } };
            count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), count);

    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    analyzer.facts = &facts;
    analyzer.imported_effects = supplied[0..count];
    try analyzer.analyze(root);

    const via_run = analyzer.lookup("viaRun") orelse return error.FunctionNotFound;
    const via_other = analyzer.lookup("viaOther") orelse return error.FunctionNotFound;
    try testing.expect(via_run.function_value_escape);
    try testing.expect(!via_run.lower_bound);
    try testing.expect(via_other.function_value_escape);
    const site = analyzer.function_value_escape orelse return error.EscapeNotRecorded;
    try testing.expectEqualStrings("run", site.name);
    try testing.expectEqual(FunctionValueEscape.Cause.sibling, site.cause);
}

test "a clean sibling module leaves the importer's escape flag clear" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    const source =
        \\import { other } from "./helper.ts";
        \\function viaOther() { return other(1); }
    ;
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer facts.deinit();

    var supplied: [1]ImportedEffect = undefined;
    var count: usize = 0;
    for (facts.imports.items) |rec| {
        if (std.mem.eql(u8, rec.imported_name, "other")) {
            supplied[count] = .{ .slot = rec.slot, .effect = .{ .callable = .{} } };
            count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), count);

    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    analyzer.facts = &facts;
    analyzer.imported_effects = supplied[0..count];
    try analyzer.analyze(root);

    const via_other = analyzer.lookup("viaOther") orelse return error.FunctionNotFound;
    try testing.expect(!via_other.function_value_escape);
    try testing.expect(analyzer.function_value_escape == null);
}

test "exports of a module with an escaped function value carry the flag" {
    const allocator = testing.allocator;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator,
        \\export function plain(n) { return n; }
        \\export const ops = { a: plain };
    , .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    try analyzer.analyze(root);
    var exports = try analyzer.exportEffects();
    defer exports.deinit(allocator);
    switch (exports.lookup("plain")) {
        .callable => |row| try testing.expect(row.function_value_escape),
        .data, .blocked => return error.CallableExportExpected,
    }
    switch (exports.lookup("ops")) {
        .callable => |row| try testing.expect(row.function_value_escape),
        .data, .blocked => return error.CallableExportExpected,
    }
}

/// `chain_len` functions, each nesting the call to its predecessor `depth`
/// array levels deep, with an egress call at the bottom.
fn nestedChainSummary(allocator: std.mem.Allocator, chain_len: usize, depth: usize) !ContractEffectSummary {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;
    try writer.writeAll("function g0(x) { return fetchSync(x); }\n");
    for (1..chain_len) |index| {
        try writer.print("function g{d}(x) {{ return ", .{index});
        for (0..depth) |_| try writer.writeAll("[");
        try writer.print("g{d}(x)", .{index - 1});
        for (0..depth) |_| try writer.writeAll("][0]");
        try writer.writeAll("; }\n");
    }
    try writer.print("function handler(req) {{ return g{d}(req); }}\n", .{chain_len - 1});
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, output.written(), .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const program = view.getBlock(root) orelse return error.ProgramExpected;
    const declaration_node = view.getListIndex(program.stmts_start, @intCast(program.stmts_count - 1));
    const declaration = view.getVarDecl(declaration_node) orelse return error.HandlerExpected;
    var module_facts = try module_facts_mod.ModuleFacts.build(allocator, view, &atoms, null);
    defer module_facts.deinit();
    var effect_facts = try buildEffectFacts(allocator, view, &atoms, root, .{
        .module_facts = &module_facts,
        .contract_projection = .{ .complete = .{ .selected_handler = declaration.init } },
    });
    defer effect_facts.deinit(allocator);
    return (try effect_facts.requireContract()).summary;
}

test "reachable effects of deeply nested call sites do not recurse natively" {
    const shallow = try nestedChainSummary(testing.allocator, 3, 2);
    try testing.expect(shallow.has_egress);
    const deep = try nestedChainSummary(testing.allocator, 60, 400);
    try testing.expectEqual(shallow, deep);
}

test "real zttp:fetch exports fetch and fetchWithRetry set has_egress and demote readOnly" {
    const fetch_row = try analyzeHandlerRow(
        \\import { fetch } from "zttp:fetch";
        \\function handler(req) { return fetch("https://example.com"); }
    );
    try testing.expect(fetch_row.has_egress);
    try testing.expect(fetch_row.writes);
    try testing.expect(!fetch_row.readOnly());

    const retry_row = try analyzeHandlerRow(
        \\import { fetchWithRetry } from "zttp:fetch";
        \\function handler(req) { return fetchWithRetry("https://example.com"); }
    );
    try testing.expect(retry_row.has_egress);
    try testing.expect(retry_row.writes);
    try testing.expect(!retry_row.readOnly());
}

test "declared callback capabilities derive writes, has_egress, and cache_reads conservatively" {
    const allocator = testing.allocator;
    const Case = struct {
        source: []const u8,
        cap: Capability,
        writes: bool,
        has_egress: bool,
        cache_reads: bool,
        read_only: bool,
    };
    const cases = [_]Case{
        .{
            .source =
            \\type NetVal = Effects<string, "network">;
            \\function run(cb: () => NetVal): Effects<string, "network"> {
            \\  return cb();
            \\}
            ,
            .cap = .network,
            .writes = true,
            .has_egress = true,
            .cache_reads = false,
            .read_only = false,
        },
        .{
            .source =
            \\type SqlVal = Effects<string, "sqlite">;
            \\function run(cb: () => SqlVal): Effects<string, "sqlite"> {
            \\  return cb();
            \\}
            ,
            .cap = .sqlite,
            .writes = true,
            .has_egress = false,
            .cache_reads = false,
            .read_only = false,
        },
        .{
            .source =
            \\type PolicyVal = Effects<string, "policy_check">;
            \\function run(cb: () => PolicyVal): Effects<string, "policy_check"> {
            \\  return cb();
            \\}
            ,
            .cap = .policy_check,
            .writes = true,
            .has_egress = false,
            .cache_reads = true,
            .read_only = false,
        },
        .{
            .source =
            \\type CryptoVal = Effects<string, "crypto">;
            \\function run(cb: () => CryptoVal): Effects<string, "crypto"> {
            \\  return cb();
            \\}
            ,
            .cap = .crypto,
            .writes = false,
            .has_egress = false,
            .cache_reads = false,
            .read_only = true,
        },
    };
    for (cases) |c| {
        var atoms = atom_table.AtomTable.init(allocator);
        defer atoms.deinit();
        var parser = try JsParser.initAdmission(allocator, allocator, c.source, .compile);
        parser.setAtomTable(&atoms);
        defer parser.deinit();
        const root = try parser.parse();
        var pool = type_pool_mod.TypePool.init(allocator);
        defer pool.deinit(allocator);
        var env = type_env_mod.TypeEnv.init(allocator, &pool);
        defer env.deinit();
        const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
        try env.populateSourceTypes(.{ .direct = .{
            .module_path = "/app/callback-effects-test.ts",
            .store = &parser.type_store,
            .ir_view = view,
            .atoms = &atoms,
        } });
        var analyzer = Analyzer.init(allocator, view, &atoms);
        defer analyzer.deinit();
        analyzer.type_source = .{ .direct = &env };
        try analyzer.analyze(root);
        const row = analyzer.lookup("run") orelse return error.FunctionNotFound;
        try testing.expect(!row.lower_bound);
        try testing.expect(row.capabilities.contains(c.cap));
        try testing.expectEqual(c.writes, row.writes);
        try testing.expectEqual(c.has_egress, row.has_egress);
        try testing.expectEqual(c.cache_reads, row.cache_reads);
        try testing.expectEqual(c.read_only, row.readOnly());
    }
}

test "declaredParamType checks scope_id so nested untyped closure param does not inherit outer pure param" {
    const allocator = testing.allocator;
    const source =
        \\function outer(cb: () => string, items: unknown[]) {
        \\  return items.map((g) => g());
        \\}
    ;
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    var parser = try JsParser.initAdmission(allocator, allocator, source, .compile);
    parser.setAtomTable(&atoms);
    defer parser.deinit();
    const root = try parser.parse();
    var pool = type_pool_mod.TypePool.init(allocator);
    defer pool.deinit(allocator);
    var env = type_env_mod.TypeEnv.init(allocator, &pool);
    defer env.deinit();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    try env.populateSourceTypes(.{ .direct = .{
        .module_path = "/app/scope-param-test.ts",
        .store = &parser.type_store,
        .ir_view = view,
        .atoms = &atoms,
    } });
    var analyzer = Analyzer.init(allocator, view, &atoms);
    defer analyzer.deinit();
    analyzer.type_source = .{ .direct = &env };
    try analyzer.analyze(root);
    const row = analyzer.lookup("outer") orelse return error.FunctionNotFound;
    try testing.expect(row.lower_bound);
}

test "non-identifier indirect callees mark the row as a lower bound" {
    const call_result = try analyzeHandlerRow(
        \\function id(x) { return x; }
        \\function makeFn() { return id; }
        \\function handler(x) { return makeFn()(x); }
    );
    try testing.expect(call_result.lower_bound);

    const indexed = try analyzeHandlerRow(
        \\function f(x) { return x; }
        \\function handler(x) { return [f][0](x); }
    );
    try testing.expect(indexed.lower_bound);

    const conditional = try analyzeHandlerRow(
        \\function a(x) { return x; }
        \\function b(x) { return x; }
        \\function handler(cond, x) { return (cond ? a : b)(x); }
    );
    try testing.expect(conditional.lower_bound);

    const obj_literal_call = try analyzeHandlerRow(
        \\function f(x) { return x; }
        \\function handler(x) { return ({ run: f }).run(x); }
    );
    try testing.expect(obj_literal_call.lower_bound);
}
