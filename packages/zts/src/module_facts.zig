//! `ModuleFacts` — an immutable import and binding index.
//!
//! This is the one part of contract construction that is a pure function of
//! the import declarations and the module binding registry. Contract builders
//! and analyzer passes share its immutable records while retaining their own
//! lookup policies. The type checker matches named imports by slot and binding
//! kind; the other consumers match slots of global references with their own filters.
//!
//! Built once, then immutable. Nothing appends to a `ModuleFacts` after
//! `build` returns. `ContractBuilder.build` therefore COPIES `modules` and
//! `functions` into the `HandlerContract` rather than moving them, which is
//! what it did before: a move is a mutation, and it would leave the index
//! empty for every later reader.
//!
//! The ordering of all three collections is load-bearing, not incidental.
//! `modules` is in first-appearance node order, `functions` is in
//! first-appearance module order, and each entry's `names` is in specifier
//! order. `virtual_modules` in the committed contract goldens is a direct
//! projection of `modules`, so a reordering here moves golden bytes.

const std = @import("std");
const contract_types = @import("zts-contracts").contract_types;
const ir = @import("zts-engine").parser.ir;
const object = @import("zts-engine").object;
const context = @import("zts-engine").context;
const module_binding = @import("zts-engine").module_binding;
const builtin_modules = @import("zts-engine").builtin_modules;
const manifest_registry_mod = @import("manifest_registry.zig");
const module_manifest = @import("zts-engine").module_manifest;
const json_utils = @import("zts-base").json_utils;
const packBindingKey = @import("binding_key.zig").packBindingKey;

const IrView = ir.IrView;
const NodeIndex = ir.NodeIndex;
const null_node = ir.null_node;
const HandlerContract = contract_types.HandlerContract;
const containsString = json_utils.containsString;

/// A tracked binding: maps a local variable slot to its `FunctionBinding`
/// metadata from the builtin module registry. `extractions` borrows from the
/// comptime binding tables, so it outlives any compile.
pub const GenericBinding = struct {
    slot: u16,
    module_specifier: []const u8,
    binding_name: []const u8,
    extractions: []const module_binding.ContractExtraction,
    flags: module_binding.ContractFlags,
};

/// Like `GenericBinding` but for partner-registered modules. The extraction
/// rules borrow from the live `ManifestRegistry`, so the registry must
/// outlive the facts.
pub const ExtensionBinding = struct {
    slot: u16,
    module_specifier: []const u8,
    binding_name: []const u8,
    extractions: []const module_manifest.ContractExtractionRule,
};

/// One imported specifier, recorded whatever its module resolves to.
///
/// This is the collection the analyzers read. It is deliberately UNFILTERED:
/// `strict_checker` and `effect_inference` record every import including
/// modules that are neither builtin nor partner-registered, while
/// `path_generator`, `flow_checker`, `bool_checker`, and `handler_verifier`
/// record only resolved ones. A superset here lets each apply its own filter at
/// read time, so no analyzer's behavior changes.
///
/// It is also distinct from `generic_bindings`, which records only functions
/// carrying contract extractions or flags: `sha256` has no `generic_bindings`
/// entry but does have an `ImportRecord`.
pub const ImportRecord = struct {
    pub const Resolution = enum { builtin, partner, unresolved };

    /// Local binding slot, retained for consumers that match raw slots.
    slot: u16,
    /// The type checker compares slot and kind, without scope or local name.
    binding_kind: ir.BindingRef.BindingKind,
    import_kind: ir.Node.ImportSpec.ImportKind,
    module_specifier: []const u8,
    /// The name as written in the import, not the local alias. For
    /// `import { env as e }` this is `env` while `slot` is `e`'s slot.
    imported_name: []const u8,
    resolution: Resolution,

    pub fn builtinDescriptor(self: *const ImportRecord) ?@import("zts-base").module_descriptors.ExportDescriptor {
        return builtin_modules.findDescriptor(self.module_specifier, self.imported_name);
    }
};

/// The binding eligibility that a consumer applies.
///
/// `module_reference` admits only references that can name a module import.
pub const ReferenceEligibility = enum {
    module_reference,
};

pub const ImportResolutionFilter = enum {
    any,
    builtin,
    partner,
    unresolved,
};

/// The bindings that the assignments of a module may write: the names at the
/// root of each target. A write through a member, as in `routes["/x"] = f` or
/// `t.x.y = f`, roots at the object. An array receiver, as in `[xs][0] = f`,
/// roots at each element, because `[xs][0]` is `xs` itself.
pub const Mutations = struct {
    /// `packBindingKey` of each root name.
    keys: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The atom of each root name, and whether an upvalue wrote it. An upvalue
    /// carries the scope and slot of its closure, so only its name can match.
    names: std.AutoHashMapUnmanaged(u16, bool) = .empty,
    /// Some root is not a name, so the write may reach any binding.
    untracked: bool = false,

    fn record(self: *Mutations, allocator: std.mem.Allocator, ir_view: IrView, target: NodeIndex) std.mem.Allocator.Error!void {
        switch (ir_view.getTag(target) orelse return self.recordUntracked()) {
            .identifier => {
                const reference = ir_view.getBinding(target) orelse return;
                try self.keys.put(allocator, packBindingKey(reference.scope_id, reference.slot), {});
                const name = try self.names.getOrPutValue(allocator, reference.name_atom, false);
                if (reference.kind == .upvalue) name.value_ptr.* = true;
            },
            .member_access, .optional_chain, .computed_access => {
                const member = ir_view.getMember(target) orelse return self.recordUntracked();
                try self.record(allocator, ir_view, member.object);
            },
            .array_literal => {
                const array = ir_view.getArray(target) orelse return self.recordUntracked();
                for (0..array.elements_count) |index| {
                    const element = ir_view.getListIndex(array.elements_start, @intCast(index));
                    if (element != null_node) try self.record(allocator, ir_view, element);
                }
            },
            // exhaustive: any other target shape is untracked and not ignored,
            // because a missed root is the unsound direction.
            else => self.recordUntracked(),
        }
    }

    fn recordUntracked(self: *Mutations) void {
        self.untracked = true;
    }

    /// True when an assignment anywhere in the module may write `binding`.
    pub fn mayWrite(self: *const Mutations, binding: ir.BindingRef) bool {
        if (self.untracked or self.keys.contains(packBindingKey(binding.scope_id, binding.slot))) return true;
        const by_upvalue = self.names.get(binding.name_atom) orelse return false;
        return by_upvalue or binding.kind == .upvalue;
    }
};

/// The immutable import index. All strings in `modules` and `functions` are
/// owned; both binding lists hold borrowed extraction rules.
pub const ModuleFacts = struct {
    allocator: std.mem.Allocator,

    /// Virtual modules imported by this handler, deduplicated, in
    /// first-appearance node order.
    modules: std.ArrayList([]const u8) = .empty,
    /// Imported names per module, merged by module specifier, in
    /// first-appearance order.
    functions: std.ArrayList(HandlerContract.FunctionEntry) = .empty,
    /// Slot-keyed bindings for builtin modules whose functions carry contract
    /// extraction rules or contract flags.
    generic_bindings: std.ArrayList(GenericBinding) = .empty,
    /// Slot-keyed bindings for partner modules whose exports carry extraction
    /// rules.
    extension_bindings: std.ArrayList(ExtensionBinding) = .empty,
    /// Every imported specifier, unfiltered. See `ImportRecord`.
    imports: std.ArrayList(ImportRecord) = .empty,
    /// The first `var_decl` or `function_decl` node of each binding, by
    /// `packBindingKey`.
    declarations: std.AutoHashMapUnmanaged(u32, NodeIndex) = .empty,
    mutations: Mutations = .{},
    /// The size of the IR that the node indexes above belong to.
    node_count: usize = 0,

    /// Walk the IR and index the virtual-module imports, the declarations, and
    /// the assignments.
    ///
    /// Takes exactly what the walk reads: the IR, the atom table that resolves
    /// specifier names, and the partner registry. It does NOT take a `TypeEnv`
    /// or a `TypeChecker`, which is the evidence that this walk is separable
    /// while the builder's other four traversals are not.
    pub fn build(
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*context.AtomTable,
        registry: ?*const manifest_registry_mod.Registry,
    ) !ModuleFacts {
        var self = ModuleFacts{ .allocator = allocator };
        errdefer self.deinit();

        const node_count = ir_view.nodeCount();
        self.node_count = node_count;
        for (0..node_count) |idx_usize| {
            const idx: NodeIndex = @intCast(idx_usize);
            const tag = ir_view.getTag(idx) orelse continue;
            if (tag == .assignment) {
                if (ir_view.getAssignment(idx)) |assignment| {
                    try self.mutations.record(allocator, ir_view, assignment.target);
                } else self.mutations.untracked = true;
                continue;
            }
            if (tag == .var_decl or tag == .function_decl) {
                const declaration = ir_view.getVarDecl(idx) orelse continue;
                const entry = try self.declarations.getOrPut(allocator, packBindingKey(declaration.binding.scope_id, declaration.binding.slot));
                if (!entry.found_existing) entry.value_ptr.* = idx;
                continue;
            }
            if (tag != .import_decl) continue;

            const import_decl = ir_view.getImportDecl(idx) orelse continue;
            const module_str = ir_view.getString(import_decl.module_idx) orelse continue;

            // Keep every import for binding resolution. Contract collections
            // contain runtime modules, without compiler-owned intrinsics.
            const resolution: ImportRecord.Resolution = blk: {
                if (builtin_modules.fromSpecifier(module_str) != null) break :blk .builtin;
                if (registry) |reg| {
                    if (reg.fromSpecifier(module_str) != null) break :blk .partner;
                }
                break :blk .unresolved;
            };
            const runtime_module = if (builtin_modules.fromSpecifier(module_str)) |binding|
                binding.intrinsic_exports.len == 0
            else
                true;
            const resolved = resolution != .unresolved and runtime_module;

            // Add module to list (deduplicated, duped)
            if (resolved and !containsString(self.modules.items, module_str)) {
                const duped = try allocator.dupe(u8, module_str);
                errdefer allocator.free(duped);
                try self.modules.append(allocator, duped);
            }

            // Scan specifiers to track function names and binding slots.
            //
            // `func_names` owns every name it holds from `consumed` onward.
            // The merge below transfers or frees them one at a time, so the
            // errdefer must not free what has already been dealt with:
            // `existing.names.append` takes ownership without removing the
            // item from `func_names.items`, so a blanket free would be a
            // double free. The original `scanImports` had no errdefer here at
            // all and leaked the whole list under allocation failure.
            var func_names: std.ArrayList([]const u8) = .empty;
            var consumed: usize = 0;
            errdefer {
                for (func_names.items[consumed..]) |n| allocator.free(n);
                func_names.deinit(allocator);
            }
            var func_module_str: []const u8 = "";

            var j: u8 = 0;
            while (j < import_decl.specifiers_count) : (j += 1) {
                const spec_idx = ir_view.getListIndex(import_decl.specifiers_start, j);
                const spec = ir_view.getImportSpec(spec_idx) orelse continue;
                const imported_name = resolveAtomName(ir_view, atoms, spec.imported_atom) orelse continue;

                // Record the import whatever its module resolved to. Owned
                // strings, because the facts outlive the parser and the atom
                // table these borrow from.
                {
                    const mod_duped = try allocator.dupe(u8, module_str);
                    errdefer allocator.free(mod_duped);
                    const nm_duped = try allocator.dupe(u8, imported_name);
                    errdefer allocator.free(nm_duped);
                    try self.imports.append(allocator, .{
                        .slot = spec.local_binding.slot,
                        .binding_kind = spec.local_binding.kind,
                        .import_kind = spec.kind,
                        .module_specifier = mod_duped,
                        .imported_name = nm_duped,
                        .resolution = resolution,
                    });
                }

                if (!resolved) continue;

                // No errdefer on `name_duped`: after a successful append the
                // list owns it and the scope errdefer above frees it, so an
                // errdefer here would free it twice when a later allocation in
                // this same iteration fails.
                const name_duped = try allocator.dupe(u8, imported_name);
                func_names.append(allocator, name_duped) catch |err| {
                    allocator.free(name_duped);
                    return err;
                };
                func_module_str = module_str;

                // Look up the function in the binding registry and track its
                // contract extraction rules and flags for the call-site scan.
                if (builtin_modules.findExport(module_str, imported_name)) |entry| {
                    const has_extractions = entry.func.contract_extractions.len > 0;
                    const has_flags = entry.func.contract_flags.sets_bearer_auth or
                        entry.func.contract_flags.sets_jwt_auth;
                    if (has_extractions or has_flags) {
                        try self.generic_bindings.append(allocator, .{
                            .slot = spec.local_binding.slot,
                            .module_specifier = entry.binding.specifier,
                            .binding_name = imported_name,
                            .extractions = entry.func.contract_extractions,
                            .flags = entry.func.contract_flags,
                        });
                    }
                } else if (registry) |reg| {
                    if (reg.findExport(module_str, imported_name)) |partner_exp| {
                        if (partner_exp.contract_extractions.items.len > 0) {
                            try self.extension_bindings.append(allocator, .{
                                .slot = spec.local_binding.slot,
                                .module_specifier = reg.fromSpecifier(module_str).?.specifier,
                                .binding_name = imported_name,
                                .extractions = partner_exp.contract_extractions.items,
                            });
                        }
                    }
                }
            }

            if (func_names.items.len > 0) {
                // Merge with existing entry for same module, or add new
                var merged = false;
                for (self.functions.items) |*existing| {
                    if (std.mem.eql(u8, existing.module, func_module_str)) {
                        for (func_names.items) |name| {
                            // Count it as dealt with before the transfer, so a
                            // failed append frees it here and the errdefer
                            // never sees it twice.
                            consumed += 1;
                            if (!containsString(existing.names.items, name)) {
                                existing.names.append(allocator, name) catch |err| {
                                    allocator.free(name);
                                    return err;
                                };
                            } else {
                                allocator.free(name);
                            }
                        }
                        func_names.deinit(allocator);
                        func_names = .empty;
                        consumed = 0;
                        merged = true;
                        break;
                    }
                }
                if (!merged) {
                    const module_duped = try allocator.dupe(u8, func_module_str);
                    errdefer allocator.free(module_duped);
                    try self.functions.append(allocator, .{
                        .module = module_duped,
                        .names = func_names,
                    });
                    // The entry owns the names now. Disarm the errdefer.
                    func_names = .empty;
                    consumed = 0;
                }
            } else {
                func_names.deinit(allocator);
            }
        }

        return self;
    }

    pub fn deinit(self: *ModuleFacts) void {
        for (self.modules.items) |s| self.allocator.free(s);
        self.modules.deinit(self.allocator);
        for (self.functions.items) |*entry| {
            self.allocator.free(entry.module);
            for (entry.names.items) |n| self.allocator.free(n);
            entry.names.deinit(self.allocator);
        }
        self.functions.deinit(self.allocator);
        self.generic_bindings.deinit(self.allocator);
        self.extension_bindings.deinit(self.allocator);
        for (self.imports.items) |rec| {
            self.allocator.free(rec.module_specifier);
            self.allocator.free(rec.imported_name);
        }
        self.imports.deinit(self.allocator);
        self.declarations.deinit(self.allocator);
        self.mutations.keys.deinit(self.allocator);
        self.mutations.names.deinit(self.allocator);
    }

    /// Preserve the type checker's named-import policy: slot and binding kind
    /// match, while scope/name do not participate. The first matching record
    /// decides the answer: the parser refuses a second declaration of one
    /// name (ZTS019), so no later record shares its slot.
    pub fn namedImportForReference(self: *const ModuleFacts, binding: ir.BindingRef) ?*const ImportRecord {
        for (self.imports.items) |*record| {
            if (record.import_kind == .named and record.slot == binding.slot and
                record.binding_kind == binding.kind) return record;
        }
        return null;
    }

    pub fn importForReference(
        self: *const ModuleFacts,
        binding: ir.BindingRef,
        eligibility: ReferenceEligibility,
        resolution_filter: ImportResolutionFilter,
    ) ?*const ImportRecord {
        if (!referenceEligible(binding, eligibility)) return null;
        for (self.imports.items) |*record| {
            if (record.slot != binding.slot or
                !resolutionMatches(record.resolution, resolution_filter)) continue;
            return record;
        }
        return null;
    }

    pub fn genericBindingForReference(
        self: *const ModuleFacts,
        binding: ir.BindingRef,
        eligibility: ReferenceEligibility,
    ) ?*const GenericBinding {
        if (!referenceEligible(binding, eligibility)) return null;
        for (self.generic_bindings.items) |*record| {
            if (record.slot == binding.slot) return record;
        }
        return null;
    }

    pub fn extensionBindingForReference(
        self: *const ModuleFacts,
        binding: ir.BindingRef,
        eligibility: ReferenceEligibility,
    ) ?*const ExtensionBinding {
        if (!referenceEligible(binding, eligibility)) return null;
        for (self.extension_bindings.items) |*record| {
            if (record.slot == binding.slot) return record;
        }
        return null;
    }

    pub fn referenceHasCategory(
        self: *const ModuleFacts,
        binding: ir.BindingRef,
        eligibility: ReferenceEligibility,
        category: module_binding.ContractCategory,
    ) bool {
        const record = self.genericBindingForReference(binding, eligibility) orelse return false;
        for (record.extractions) |extraction| {
            if (extraction.category == category) return true;
        }
        return false;
    }

    /// Deep-copy `modules` for a `HandlerContract`, which owns its strings.
    /// The index keeps its own copy so later readers still see the imports.
    pub fn cloneModules(self: *const ModuleFacts, allocator: std.mem.Allocator) !std.ArrayList([]const u8) {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }
        try out.ensureTotalCapacityPrecise(allocator, self.modules.items.len);
        for (self.modules.items) |s| {
            const duped = try allocator.dupe(u8, s);
            errdefer allocator.free(duped);
            try out.append(allocator, duped);
        }
        return out;
    }

    /// Deep-copy `functions` for a `HandlerContract`. See `cloneModules`.
    pub fn cloneFunctions(self: *const ModuleFacts, allocator: std.mem.Allocator) !std.ArrayList(HandlerContract.FunctionEntry) {
        var out: std.ArrayList(HandlerContract.FunctionEntry) = .empty;
        errdefer {
            for (out.items) |*entry| {
                allocator.free(entry.module);
                for (entry.names.items) |n| allocator.free(n);
                entry.names.deinit(allocator);
            }
            out.deinit(allocator);
        }
        try out.ensureTotalCapacityPrecise(allocator, self.functions.items.len);
        for (self.functions.items) |entry| {
            const module_duped = try allocator.dupe(u8, entry.module);
            errdefer allocator.free(module_duped);

            var names: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (names.items) |n| allocator.free(n);
                names.deinit(allocator);
            }
            try names.ensureTotalCapacityPrecise(allocator, entry.names.items.len);
            for (entry.names.items) |n| {
                const name_duped = try allocator.dupe(u8, n);
                errdefer allocator.free(name_duped);
                try names.append(allocator, name_duped);
            }

            try out.append(allocator, .{ .module = module_duped, .names = names });
        }
        return out;
    }
};

/// The names of the ambient globals that return a Result. `abi_types.zig`
/// registers each of them.
/// The index a reader uses: one that the caller injects, or a private one that
/// the reader builds on first use.
pub const LazyFacts = struct {
    /// Injected index. It must outlive the reader.
    borrowed: ?*const ModuleFacts = null,
    owned: ?ModuleFacts = null,

    /// The injected index, or the private one, built here if it is absent. The
    /// build arguments have no effect on an index that exists.
    pub fn get(
        self: *LazyFacts,
        allocator: std.mem.Allocator,
        ir_view: IrView,
        atoms: ?*context.AtomTable,
        registry: ?*const manifest_registry_mod.Registry,
    ) !*const ModuleFacts {
        if (self.borrowed) |facts| return facts;
        if (self.owned == null) self.owned = try ModuleFacts.build(allocator, ir_view, atoms, registry);
        return &self.owned.?;
    }

    /// The index if one exists. Never builds one.
    pub fn peek(self: *const LazyFacts) ?*const ModuleFacts {
        if (self.borrowed) |facts| return facts;
        if (self.owned) |*owned| return owned;
        return null;
    }

    pub fn deinit(self: *LazyFacts) void {
        if (self.owned) |*owned| owned.deinit();
    }
};

pub const result_globals = [_][]const u8{ "requestJson", "requestText" };

/// What a call that returns a Result names. `func` and `module_name` are null
/// for an ambient global; the strings are borrowed from the module binding
/// registry or from `result_globals`.
pub const ResultCall = struct {
    func: ?*const module_binding.FunctionBinding,
    module_name: ?[]const u8,
    func_name: []const u8,
};

/// The name of the ambient Result global that an identifier names. A local,
/// argument, upvalue, or declared global that shadows the name is not the
/// global, so only an undeclared global qualifies.
pub fn resultGlobal(ir_view: IrView, atoms: ?*context.AtomTable, identifier: NodeIndex) ?[]const u8 {
    if (ir_view.getTag(identifier) != .identifier) return null;
    const binding = ir_view.getBinding(identifier) orelse return null;
    if (binding.kind != .undeclared_global) return null;
    const name = resolveAtomName(ir_view, atoms, binding.name_atom) orelse return null;
    for (result_globals) |global| {
        if (std.mem.eql(u8, name, global)) return global;
    }
    return null;
}

/// The one rule that decides whether a call returns a Result. A call does
/// exactly when its callee is an undeclared global named in `result_globals`,
/// or resolves through a builtin import to an export with `returns == .result`.
/// A call through a local, a parameter, or a `const` alias names no import, so
/// it returns null here; the verifier refuses such an alias (ZTS217, ZTS303).
/// Without `facts` only the globals qualify.
pub fn resultCall(
    facts: ?*const ModuleFacts,
    ir_view: IrView,
    atoms: ?*context.AtomTable,
    node: NodeIndex,
) ?ResultCall {
    if (ir_view.getTag(node) != .call) return null;
    const call = ir_view.getCall(node) orelse return null;
    if (resultGlobal(ir_view, atoms, call.callee)) |name| {
        return .{ .func = null, .module_name = null, .func_name = name };
    }
    const index = facts orelse return null;
    if (ir_view.getTag(call.callee) != .identifier) return null;
    const binding = ir_view.getBinding(call.callee) orelse return null;
    const record = index.importForReference(binding, .module_reference, .builtin) orelse return null;
    const found = builtin_modules.findExport(record.module_specifier, record.imported_name) orelse return null;
    if (found.func.returns != .result) return null;
    return .{ .func = found.func, .module_name = found.binding.specifier, .func_name = found.func.name };
}

fn referenceEligible(binding: ir.BindingRef, eligibility: ReferenceEligibility) bool {
    return switch (eligibility) {
        .module_reference => binding.kind == .global or binding.kind == .undeclared_global,
    };
}

fn resolutionMatches(
    resolution: ImportRecord.Resolution,
    filter: ImportResolutionFilter,
) bool {
    return switch (filter) {
        .any => true,
        .builtin => resolution == .builtin,
        .partner => resolution == .partner,
        .unresolved => resolution == .unresolved,
    };
}

pub fn resolveAtomName(ir_view: IrView, atoms: ?*context.AtomTable, atom_idx: u16) ?[]const u8 {
    if (atoms) |table| {
        // With atom table: predefined atoms first, then the dynamic table.
        const atom: object.Atom = @fromBackingInt(@intCast(atom_idx));
        if (atom.toPredefinedName()) |name| return name;
        return table.getName(atom);
    }
    // Without an atom table (standalone parser): predefined atoms and string
    // constants share the u16 index space. String constants take priority
    // because import specifiers, the main use case here, go through addString;
    // predefined atom names are keywords and builtins, never import specifier
    // names.
    if (ir_view.getString(atom_idx)) |name| return name;
    const atom: object.Atom = @fromBackingInt(@intCast(atom_idx));
    return atom.toPredefinedName();
}

// ---------------------------------------------------------------------------
// Tests
//
// These carry more weight than they look like they do. The four committed
// contract goldens observe `modules` (as `virtual_modules`) but nothing
// emits `functions`, and `contract_json_parser.zig` never parses the
// `functions` key that the writer emits, so a writer round-trip cannot cover
// it either. Break the merge or the dedup below and no golden byte moves.
// This block is the only gate on that behavior.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "contract modules exclude compiler intrinsic imports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var harness = try Harness.init(allocator, "import { nominal as make } from \"zttp:core\";\n");
    defer harness.deinit(allocator);
    var facts = try ModuleFacts.build(allocator, harness.view(), &harness.atoms, null);
    defer facts.deinit();
    var modules = try facts.cloneModules(allocator);
    defer modules.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), modules.items.len);
    var functions = try facts.cloneFunctions(allocator);
    defer functions.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), functions.items.len);
}

/// Parse `source` and build the index over it. The caller owns the returned
/// facts; `Harness.deinit` frees the parser and atom table that the facts
/// borrowed names from, so call it only after the assertions.
const Harness = struct {
    parser: @import("zts-engine").parser.JsParser,
    atoms: context.AtomTable,

    fn init(allocator: std.mem.Allocator, source: []const u8) !*Harness {
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);

        self.* = .{
            .parser = try @import("zts-engine").parser.JsParser.initAdmission(allocator, allocator, source, .compile),
            .atoms = context.AtomTable.init(allocator),
        };
        errdefer {
            self.parser.deinit();
            self.atoms.deinit();
        }

        self.parser.setAtomTable(&self.atoms);
        _ = try self.parser.parse();
        return self;
    }

    fn view(self: *Harness) IrView {
        return IrView.fromIRStore(&self.parser.nodes, &self.parser.constants);
    }

    fn deinit(self: *Harness, allocator: std.mem.Allocator) void {
        self.parser.deinit();
        self.atoms.deinit();
        allocator.destroy(self);
    }
};

test "module facts index a builtin import" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator, "import { env } from \"zttp:env\";\n");
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expect(containsString(facts.modules.items, "zttp:env"));
    try testing.expectEqual(@as(usize, 1), facts.functions.items.len);
    try testing.expectEqualStrings("zttp:env", facts.functions.items[0].module);
    try testing.expectEqualStrings("env", facts.functions.items[0].names.items[0]);
}

test "module facts keep first-appearance module order" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator,
        \\import { sha256 } from "zttp:crypto";
        \\import { env } from "zttp:env";
        \\import { uuid } from "zttp:id";
    );
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    // Order is what the goldens pin. Sorting or hashing here moves bytes in
    // `virtual_modules`.
    try testing.expectEqual(@as(usize, 3), facts.modules.items.len);
    try testing.expectEqualStrings("zttp:crypto", facts.modules.items[0]);
    try testing.expectEqualStrings("zttp:env", facts.modules.items[1]);
    try testing.expectEqualStrings("zttp:id", facts.modules.items[2]);
}

test "module facts merge two imports of one module into one entry" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator,
        \\import { sha256 } from "zttp:crypto";
        \\import { base64Encode } from "zttp:crypto";
    );
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 1), facts.modules.items.len);
    try testing.expectEqual(@as(usize, 1), facts.functions.items.len);
    try testing.expectEqual(@as(usize, 2), facts.functions.items[0].names.items.len);
    try testing.expectEqualStrings("sha256", facts.functions.items[0].names.items[0]);
    try testing.expectEqualStrings("base64Encode", facts.functions.items[0].names.items[1]);
}

test "module facts deduplicate a name imported under two aliases" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator,
        \\import { sha256 as a } from "zttp:crypto";
        \\import { sha256 as b } from "zttp:crypto";
    );
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    // The duplicate is freed rather than appended. If the free is dropped the
    // testing allocator reports the leak here and nowhere else.
    try testing.expectEqual(@as(usize, 1), facts.functions.items.len);
    try testing.expectEqual(@as(usize, 1), facts.functions.items[0].names.items.len);
    try testing.expectEqualStrings("sha256", facts.functions.items[0].names.items[0]);
}

test "module facts skip a module that is neither builtin nor registered" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator, "import { thing } from \"zttp-ext:unknown\";\n");
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expect(!containsString(facts.modules.items, "zttp-ext:unknown"));
    try testing.expectEqual(@as(usize, 0), facts.functions.items.len);
}

test "module facts record a slot binding for a function with extraction rules" {
    const allocator = testing.allocator;
    // `env` carries contract extractions: that is what puts it in
    // generic_bindings for the call-site scan to find by slot.
    const h = try Harness.init(allocator,
        \\import { env } from "zttp:env";
        \\const k = env("KEY");
    );
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 1), facts.generic_bindings.items.len);
    const gb = facts.generic_bindings.items[0];
    try testing.expectEqualStrings("zttp:env", gb.module_specifier);
    try testing.expectEqualStrings("env", gb.binding_name);
    // The env binding declares one extraction: the env-variable name in
    // argument 0 (packages/modules/src/platform/env.zig).
    try testing.expectEqual(@as(usize, 1), gb.extractions.len);
    try testing.expectEqual(@as(u8, 0), gb.extractions[0].arg_position);
    try testing.expectEqual(module_binding.ContractCategory.env, gb.extractions[0].category);
}

test "module facts index a partner import through the registry" {
    const allocator = testing.allocator;
    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stripe",
        \\  "backend": "native-zig",
        \\  "requiredCapabilities": ["network"],
        \\  "exports": [
        \\    { "name": "chargeCard", "effect": "write", "returns": "result" }
        \\  ]
        \\}
    ;
    var manifest = try module_manifest.parse(allocator, manifest_json);
    errdefer manifest.deinit(allocator);

    var registry = manifest_registry_mod.Registry.init(allocator);
    defer registry.deinit();
    try registry.register(manifest);

    const h = try Harness.init(allocator, "import { chargeCard } from \"zttp-ext:stripe\";\n");
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, &registry);
    defer facts.deinit();

    try testing.expect(containsString(facts.modules.items, "zttp-ext:stripe"));
    try testing.expectEqual(@as(usize, 1), facts.functions.items.len);
    try testing.expectEqualStrings("zttp-ext:stripe", facts.functions.items[0].module);
    try testing.expectEqualStrings("chargeCard", facts.functions.items[0].names.items[0]);
}

test "cloned modules and functions match the index and own their storage" {
    const allocator = testing.allocator;
    const h = try Harness.init(allocator,
        \\import { sha256, base64Encode } from "zttp:crypto";
        \\import { env } from "zttp:env";
    );
    defer h.deinit(allocator);

    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();

    var modules = try facts.cloneModules(allocator);
    defer {
        for (modules.items) |s| allocator.free(s);
        modules.deinit(allocator);
    }
    var functions = try facts.cloneFunctions(allocator);
    defer {
        for (functions.items) |*e| {
            allocator.free(e.module);
            for (e.names.items) |n| allocator.free(n);
            e.names.deinit(allocator);
        }
        functions.deinit(allocator);
    }

    try testing.expectEqual(facts.modules.items.len, modules.items.len);
    for (facts.modules.items, modules.items) |want, got| {
        try testing.expectEqualStrings(want, got);
        // Separate storage, not an aliased slice: the contract must survive
        // the index being freed.
        try testing.expect(want.ptr != got.ptr);
    }

    try testing.expectEqual(facts.functions.items.len, functions.items.len);
    for (facts.functions.items, functions.items) |want, got| {
        try testing.expectEqualStrings(want.module, got.module);
        try testing.expect(want.module.ptr != got.module.ptr);
        try testing.expectEqual(want.names.items.len, got.names.items.len);
        for (want.names.items, got.names.items) |wn, gn| {
            try testing.expectEqualStrings(wn, gn);
            try testing.expect(wn.ptr != gn.ptr);
        }
    }
}

const import_corpus = @import("tests/import_corpus.zig");

test "every import is recorded, whatever its module resolves to" {
    const a = testing.allocator;

    // A builtin, an unresolved module, and an alias. All three appear in
    // `imports`; only the builtin reaches `modules`.
    const h = try Harness.init(a,
        \\import { env as e } from "zttp:env";
        \\import { thing } from "zttp-ext:unknown";
    );
    defer h.deinit(a);

    var facts = try ModuleFacts.build(a, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 2), facts.imports.items.len);

    const first = facts.imports.items[0];
    try testing.expectEqualStrings("zttp:env", first.module_specifier);
    // The imported name, not the local alias.
    try testing.expectEqualStrings("env", first.imported_name);
    try testing.expectEqual(ImportRecord.Resolution.builtin, first.resolution);

    const second = facts.imports.items[1];
    try testing.expectEqualStrings("zttp-ext:unknown", second.module_specifier);
    try testing.expectEqualStrings("thing", second.imported_name);
    try testing.expectEqual(ImportRecord.Resolution.unresolved, second.resolution);

    // The unresolved module must NOT leak into the four collections:
    // that is what keeps ContractBuilder's output and the contract goldens
    // unchanged.
    try testing.expectEqual(@as(usize, 1), facts.modules.items.len);
    try testing.expectEqualStrings("zttp:env", facts.modules.items[0]);
    try testing.expectEqual(@as(usize, 1), facts.functions.items.len);
    try testing.expectEqualStrings("zttp:env", facts.functions.items[0].module);
}

test "a function with no extractions is in imports but not generic_bindings" {
    const a = testing.allocator;
    // The gap that made the index unusable by the six analyzers before C1.
    const h = try Harness.init(a, "import { sha256 } from \"zttp:crypto\";\n");
    defer h.deinit(a);

    var facts = try ModuleFacts.build(a, h.view(), &h.atoms, null);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 0), facts.generic_bindings.items.len);
    try testing.expectEqual(@as(usize, 1), facts.imports.items.len);
    try testing.expectEqualStrings("sha256", facts.imports.items[0].imported_name);
    try testing.expectEqual(ImportRecord.Resolution.builtin, facts.imports.items[0].resolution);
}

test "a partner import is recorded as partner" {
    const a = testing.allocator;
    const manifest_json =
        \\{
        \\  "schemaVersion": 1,
        \\  "specifier": "zttp-ext:stripe",
        \\  "backend": "native-zig",
        \\  "requiredCapabilities": ["network"],
        \\  "exports": [
        \\    { "name": "chargeCard", "effect": "write", "returns": "result" }
        \\  ]
        \\}
    ;
    var manifest = try module_manifest.parse(a, manifest_json);
    errdefer manifest.deinit(a);
    var registry = manifest_registry_mod.Registry.init(a);
    defer registry.deinit();
    try registry.register(manifest);

    const h = try Harness.init(a, "import { chargeCard } from \"zttp-ext:stripe\";\n");
    defer h.deinit(a);

    var facts = try ModuleFacts.build(a, h.view(), &h.atoms, &registry);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 1), facts.imports.items.len);
    try testing.expectEqual(ImportRecord.Resolution.partner, facts.imports.items[0].resolution);
}

test "the whole shared corpus builds an index without error" {
    // Cheap coverage that every case the six differential tests will run over
    // is at least parseable and indexable. A corpus entry that fails to parse
    // would make a later differential test vacuously pass.
    const a = testing.allocator;
    for (import_corpus.cases) |case| {
        const h = Harness.init(a, case.source) catch |err| {
            std.debug.print("\ncorpus case failed to parse: {s}\n", .{case.label});
            return err;
        };
        defer h.deinit(a);

        var facts = try ModuleFacts.build(a, h.view(), &h.atoms, null);
        defer facts.deinit();

        // Every recorded import must carry a non-empty specifier and name, so a
        // later test comparing against a scan cannot match on empty strings.
        for (facts.imports.items) |rec| {
            try testing.expect(rec.module_specifier.len > 0);
            try testing.expect(rec.imported_name.len > 0);
            // Both strings are read out of the case source, so they occur in it.
            try testing.expect(std.mem.find(u8, case.source, rec.module_specifier) != null);
            try testing.expect(std.mem.find(u8, case.source, rec.imported_name) != null);
        }
    }
}

test "module facts survive allocation failure at every step" {
    const source =
        \\import { sha256, base64Encode } from "zttp:crypto";
        \\import { env } from "zttp:env";
        \\import { sha256 as digest } from "zttp:crypto";
    ;
    // Parse with the ordinary allocator and run the failing allocator over
    // `build` and the two clones only. The ladder is evidence about the code
    // this file adds; whether the parser is allocation-failure clean is a
    // separate question with a separate owner.
    const h = try Harness.init(testing.allocator, source);
    defer h.deinit(testing.allocator);

    const Ctx = struct {
        fn run(allocator: std.mem.Allocator, view: IrView, atoms: *context.AtomTable) !void {
            var facts = try ModuleFacts.build(allocator, view, atoms, null);
            defer facts.deinit();

            var modules = try facts.cloneModules(allocator);
            defer {
                for (modules.items) |s| allocator.free(s);
                modules.deinit(allocator);
            }
            var functions = try facts.cloneFunctions(allocator);
            defer {
                for (functions.items) |*e| {
                    allocator.free(e.module);
                    for (e.names.items) |n| allocator.free(n);
                    e.names.deinit(allocator);
                }
                functions.deinit(allocator);
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Ctx.run, .{ h.view(), &h.atoms });
}

test "the index resolves import names with no atom table" {
    // The gap that nine bool_checker sound-mode tests found and this file's
    // corpus test missed: `checkSourceFull` builds a checker with no atom table,
    // and without the string-constant fallback the index resolves no names at
    // all. Pinned here so the fallback cannot be removed as dead code.
    const a = testing.allocator;

    var parser = try @import("zts-engine").parser.JsParser.initAdmission(a, a, "import { env } from \"zttp:env\";\n", .compile);
    defer parser.deinit();
    // No setAtomTable: this is the standalone-parser path.
    _ = try parser.parse();
    const view = IrView.fromIRStore(&parser.nodes, &parser.constants);

    var facts = try ModuleFacts.build(a, view, null, null);
    defer facts.deinit();

    try testing.expectEqual(@as(usize, 1), facts.imports.items.len);
    try testing.expectEqualStrings("zttp:env", facts.imports.items[0].module_specifier);
    try testing.expectEqualStrings("env", facts.imports.items[0].imported_name);
    try testing.expect(containsString(facts.modules.items, "zttp:env"));
}

// ---------------------------------------------------------------------------
// The Result call classifier
//
// One rule decides whether a call returns a Result: the callee is an
// undeclared global named in `result_globals`, or it resolves through a
// builtin import to an export with `returns == .result`. `BoolChecker`,
// `HandlerVerifier`, and the proof lowering call `resultCall`, so these tests
// bound all three. A call through a local `const` alias is out of the rule on
// purpose: the profile refuses the alias (ZTS217 for an import, ZTS303 for a
// global), and the cell records that the classifier alone does not see it.
// ---------------------------------------------------------------------------

/// The call node whose callee is an identifier. Each source below holds one.
fn identifierCall(ir_view: IrView) ?NodeIndex {
    for (0..ir_view.nodeCount()) |index| {
        const node: NodeIndex = @intCast(index);
        if (ir_view.getTag(node) != .call) continue;
        const call = ir_view.getCall(node) orelse continue;
        if (ir_view.getTag(call.callee) == .identifier) return node;
    }
    return null;
}

fn classifyCall(allocator: std.mem.Allocator, source: []const u8) !?ResultCall {
    const h = try Harness.init(allocator, source);
    defer h.deinit(allocator);
    var facts = try ModuleFacts.build(allocator, h.view(), &h.atoms, null);
    defer facts.deinit();
    const node = identifierCall(h.view()) orelse return error.TestUnexpectedResult;
    return resultCall(&facts, h.view(), &h.atoms, node);
}

fn expectResultCall(actual: ?ResultCall, module_name: ?[]const u8, func_name: []const u8) !void {
    const call = actual orelse return error.TestExpectedResultCall;
    try testing.expectEqualStrings(func_name, call.func_name);
    try testing.expectEqual(module_name == null, call.module_name == null);
    if (module_name) |expected| try testing.expectEqualStrings(expected, call.module_name.?);
    try testing.expectEqual(module_name == null, call.func == null);
}

const handler_head = "function handler(req: Request): Response {{\n";
const handler_tail = "  return Response.text(\"a\");\n}}\n";

test "census: a call returns a Result exactly when its callee is a builtin Result export" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var result_exports: usize = 0;
    for (builtin_modules.all) |binding| {
        for (binding.exports) |export_fn| {
            const module_name = binding.specifier;
            const name = export_fn.name;
            // Direct import: the callee resolves to the export.
            const direct = try std.fmt.allocPrint(
                allocator,
                "import {{ {1s} }} from \"{0s}\";\n" ++ handler_head ++ "  const r = {1s}();\n" ++ handler_tail,
                .{ module_name, name },
            );
            // Aliased import: the local name differs and the export is the same.
            const aliased = try std.fmt.allocPrint(
                allocator,
                "import {{ {1s} as zz }} from \"{0s}\";\n" ++ handler_head ++ "  const r = zz();\n" ++ handler_tail,
                .{ module_name, name },
            );
            // A call through a local `const`: the callee names a local, no import.
            const through_const = try std.fmt.allocPrint(
                allocator,
                "import {{ {1s} }} from \"{0s}\";\n" ++ handler_head ++ "  const f = {1s};\n  const r = f();\n" ++ handler_tail,
                .{ module_name, name },
            );
            // A shadowing parameter of the same name is refused at parse (ZTS069),
            // so no classifier ever reads that shape.
            const shadowed = try std.fmt.allocPrint(
                allocator,
                "import {{ {1s} }} from \"{0s}\";\nfunction g({1s}: number): number {{\n  return {1s}();\n}}\n" ++ handler_head ++ handler_tail,
                .{ module_name, name },
            );
            try testing.expect(std.meta.isError(Harness.init(allocator, shadowed)));

            if (export_fn.returns == .result) {
                result_exports += 1;
                try expectResultCall(try classifyCall(allocator, direct), module_name, name);
                try expectResultCall(try classifyCall(allocator, aliased), module_name, name);
            } else {
                try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, direct));
                try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, aliased));
            }
            try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, through_const));
        }
    }
    // The registry floor: change this count together with a Result export.
    try testing.expectEqual(@as(usize, 26), result_exports);
}

test "census: a call returns a Result when its callee is an undeclared Result global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try testing.expectEqual(@as(usize, 2), result_globals.len);
    for (result_globals) |name| {
        // Direct call of the ambient global: a Result.
        try expectResultCall(try classifyCall(allocator, try std.fmt.allocPrint(
            allocator,
            handler_head ++ "  const r = {0s}(req);\n" ++ handler_tail,
            .{name},
        )), null, name);
        // A module-level function of the same name is a declared global: not the ambient one.
        try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, try std.fmt.allocPrint(
            allocator,
            "function {0s}(a: Request): Request {{ return a; }}\n" ++ handler_head ++ "  const r = {0s}(req);\n" ++ handler_tail,
            .{name},
        )));
        // A parameter of the same name shadows the global.
        try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, try std.fmt.allocPrint(
            allocator,
            "function g({0s}: number): number {{\n  return {0s}();\n}}\n" ++ handler_head ++ handler_tail,
            .{name},
        )));
        // A local `const` of the same name shadows the global.
        try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, try std.fmt.allocPrint(
            allocator,
            handler_head ++ "  const {0s} = 1;\n  const r = {0s}(req);\n" ++ handler_tail,
            .{name},
        )));
        // A call through a local `const` alias names a local (the verifier refuses the alias, ZTS303).
        try testing.expectEqual(@as(?ResultCall, null), try classifyCall(allocator, try std.fmt.allocPrint(
            allocator,
            handler_head ++ "  const f = {0s};\n  const r = f(req);\n" ++ handler_tail,
            .{name},
        )));
    }
}
