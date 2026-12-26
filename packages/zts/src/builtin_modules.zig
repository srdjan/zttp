//! Built-in Module Registry
//!
//! Lists all built-in virtual module bindings. This is the single source of
//! truth for which modules exist - all consumers (resolver, type checker,
//! verifier, contract builder) read from this list.
//!
//! The list is a fixed array; the build adds no third-party modules.

const descriptors = @import("zts-base").module_descriptors;
const mb = @import("module_binding.zig");
const adapter = @import("module_binding_adapter.zig");
const ModuleBinding = mb.ModuleBinding;
const file_io = @import("file_io.zig");
const contract_types = @import("zts-contracts").contract_types;
const module_authorization = @import("zts-base").module_authorization;
const std = @import("std");
const modules = @import("zttp-modules");
const core_intrinsics = @import("core_intrinsics.zig");

// Namespaced to avoid shadowing the `<name>_binding` locals used in the
// governance-assertion tests at the bottom of this file.
const ported = struct {
    const env = adapter.adaptModuleBinding(modules.catalog.env);
    const crypto = adapter.adaptModuleBinding(modules.catalog.crypto);
    const router = adapter.adaptModuleBinding(modules.catalog.router);
    const auth = adapter.adaptModuleBinding(modules.catalog.auth);
    const validate = adapter.adaptModuleBinding(modules.catalog.validate);
    const decode = adapter.adaptModuleBinding(modules.catalog.decode);
    const cache = adapter.adaptModuleBinding(modules.catalog.cache);
    const ratelimit = adapter.adaptModuleBinding(modules.catalog.ratelimit);
    const url = adapter.adaptModuleBinding(modules.catalog.url);
    const id = adapter.adaptModuleBinding(modules.catalog.id);
    const http = adapter.adaptModuleBinding(modules.catalog.http_mod);
    const log = adapter.adaptModuleBinding(modules.catalog.log);
    const text = adapter.adaptModuleBinding(modules.catalog.text);
    const time = adapter.adaptModuleBinding(modules.catalog.time);
    const sse = adapter.adaptModuleBinding(modules.catalog.sse);
};

// installState helpers run during runtime bootstrap, outside any
// module invocation — they can't go through the SDK's handle-gated
// setModuleState and stay on this side of the peer-package boundary.
const sql_mod = @import("modules/data/sql.zig");
const fetch_mod = @import("modules/net/fetch.zig");

// These modules use engine-owned values and context state.
const collections_mod = @import("modules/data/collections.zig");
const bytes_mod = @import("modules/data/bytes_mod.zig");
const json_mod = @import("modules/data/json_mod.zig");
const result_mod = @import("modules/data/result_mod.zig");

/// All in-tree virtual module bindings, in registration order.
pub const builtins = [_]ModuleBinding{
    ported.env,
    ported.crypto,
    ported.router,
    ported.auth,
    ported.validate,
    ported.decode,
    ported.cache,
    collections_mod.binding,
    bytes_mod.binding,
    json_mod.binding,
    result_mod.binding,
    sql_mod.binding,
    ported.url,
    ported.id,
    ported.http,
    ported.log,
    ported.text,
    ported.time,
    ported.ratelimit,
    fetch_mod.binding,
    ported.sse,
    core_intrinsics.binding,
};

/// The registry: runtime modules and compiler-owned intrinsic modules.
pub const all = builtins;

/// Semantic metadata projected in registration order from the runtime declarations.
/// Runtime registration and registry identity continue to use `all`.
pub const metadata = descriptors.describeModules(&all);

pub const BuiltinGovernanceEntry = struct {
    specifier: []const u8,
    module_path: []const u8,
    spec_path: []const u8,
};

pub const builtin_governance_entries = [_]BuiltinGovernanceEntry{
    .{ .specifier = "zttp:env", .module_path = "packages/modules/src/platform/env.zig", .spec_path = "packages/modules/module-specs/platform/env.json" },
    .{ .specifier = "zttp:crypto", .module_path = "packages/modules/src/security/crypto.zig", .spec_path = "packages/modules/module-specs/security/crypto.json" },
    .{ .specifier = "zttp:router", .module_path = "packages/modules/src/http/router.zig", .spec_path = "packages/modules/module-specs/http/router.json" },
    .{ .specifier = "zttp:auth", .module_path = "packages/modules/src/security/auth.zig", .spec_path = "packages/modules/module-specs/security/auth.json" },
    .{ .specifier = "zttp:validate", .module_path = "packages/modules/src/security/validate.zig", .spec_path = "packages/modules/module-specs/security/validate.json" },
    .{ .specifier = "zttp:decode", .module_path = "packages/modules/src/security/decode.zig", .spec_path = "packages/modules/module-specs/security/decode.json" },
    .{ .specifier = "zttp:cache", .module_path = "packages/modules/src/data/cache.zig", .spec_path = "packages/modules/module-specs/data/cache.json" },
    .{ .specifier = "zttp:collections", .module_path = "packages/zts/src/modules/data/collections.zig", .spec_path = "packages/modules/module-specs/data/collections.json" },
    .{ .specifier = "zttp:bytes", .module_path = "packages/zts/src/modules/data/bytes_mod.zig", .spec_path = "packages/modules/module-specs/data/bytes.json" },
    .{ .specifier = "zttp:json", .module_path = "packages/zts/src/modules/data/json_mod.zig", .spec_path = "packages/modules/module-specs/data/json.json" },
    .{ .specifier = "zttp:result", .module_path = "packages/zts/src/modules/data/result_mod.zig", .spec_path = "packages/modules/module-specs/data/result.json" },
    .{ .specifier = "zttp:sql", .module_path = "packages/modules/src/data/sql.zig", .spec_path = "packages/modules/module-specs/data/sql.json" },
    .{ .specifier = "zttp:url", .module_path = "packages/modules/src/http/url.zig", .spec_path = "packages/modules/module-specs/http/url.json" },
    .{ .specifier = "zttp:id", .module_path = "packages/modules/src/platform/id.zig", .spec_path = "packages/modules/module-specs/platform/id.json" },
    .{ .specifier = "zttp:http", .module_path = "packages/modules/src/http/http_mod.zig", .spec_path = "packages/modules/module-specs/http/http-mod.json" },
    .{ .specifier = "zttp:log", .module_path = "packages/modules/src/platform/log.zig", .spec_path = "packages/modules/module-specs/platform/log.json" },
    .{ .specifier = "zttp:text", .module_path = "packages/modules/src/platform/text.zig", .spec_path = "packages/modules/module-specs/platform/text.json" },
    .{ .specifier = "zttp:time", .module_path = "packages/modules/src/platform/time.zig", .spec_path = "packages/modules/module-specs/platform/time.json" },
    .{ .specifier = "zttp:ratelimit", .module_path = "packages/modules/src/data/ratelimit.zig", .spec_path = "packages/modules/module-specs/data/ratelimit.json" },
    .{ .specifier = "zttp:fetch", .module_path = "packages/modules/src/net/fetch.zig", .spec_path = "packages/modules/module-specs/net/fetch.json" },
    .{ .specifier = "zttp:sse", .module_path = "packages/modules/src/net/sse.zig", .spec_path = "packages/modules/module-specs/net/sse.json" },
    .{ .specifier = "zttp:core", .module_path = "packages/zts/src/core_intrinsics.zig", .spec_path = "packages/modules/module-specs/core.json" },
};

comptime {
    if (builtin_governance_entries.len != builtins.len) {
        @compileError("builtin_governance_entries must stay in sync with builtin_modules.builtins");
    }
    for (builtin_governance_entries, builtins) |entry, binding| {
        if (!std.mem.eql(u8, entry.specifier, binding.specifier)) {
            @compileError("builtin_governance_entries specifier drift: " ++ entry.specifier ++ " vs " ++ binding.specifier);
        }
    }
    for (modules.all_bindings) |module_binding| {
        if (!hasBuiltinSpecifier(module_binding.specifier)) {
            @compileError("zttp-modules binding missing from builtin registry: " ++ module_binding.specifier);
        }
    }
}

// Each module types its state slot by hand; join every literal to the registry.
comptime {
    const slots = @import("zts-base").module_slots.Slot;
    const pairs = .{
        .{ modules.data.sql.MODULE_STATE_SLOT, slots.sql },
        .{ modules.security.validate.MODULE_STATE_SLOT, slots.validate },
        .{ modules.data.cache.MODULE_STATE_SLOT, slots.cache },
        .{ modules.data.ratelimit.MODULE_STATE_SLOT, slots.ratelimit },
        .{ modules.net.fetch.MODULE_STATE_SLOT, slots.fetch },
    };
    for (pairs) |pair| {
        if (pair[0] != @backingInt(pair[1])) @compileError("module state slot literal drifted from module_slots.Slot." ++ @tagName(pair[1]));
    }
}

pub fn governanceEntries() []const BuiltinGovernanceEntry {
    return &builtin_governance_entries;
}

fn hasBuiltinSpecifier(comptime specifier: []const u8) bool {
    for (builtins) |binding| {
        if (std.mem.eql(u8, binding.specifier, specifier)) return true;
    }
    return false;
}

// Validate all bindings at compile time. Produces compile errors for
// duplicate specifiers, duplicate function names, or state inconsistency.
comptime {
    mb.validateBindings(&all);
}

/// Look up a built-in module by specifier string.
pub fn fromSpecifier(specifier: []const u8) ?*const ModuleBinding {
    for (&all) |*b| {
        if (std.mem.eql(u8, b.specifier, specifier)) return b;
    }
    return null;
}

/// Look up semantic metadata without exposing callbacks or lifecycle hooks.
pub fn descriptorFromSpecifier(specifier: []const u8) ?*const descriptors.ModuleDescriptor {
    for (&metadata) |*descriptor| {
        if (std.mem.eql(u8, descriptor.specifier, specifier)) return descriptor;
    }
    return null;
}

pub fn findDescriptor(specifier: []const u8, export_name: []const u8) ?descriptors.ExportDescriptor {
    const descriptor = descriptorFromSpecifier(specifier) orelse return null;
    for (descriptor.exports) |*function| {
        if (std.mem.eql(u8, function.name, export_name)) {
            return .{ .module = descriptor, .function = function };
        }
    }
    return null;
}

pub fn findIntrinsic(specifier: []const u8, export_name: []const u8) ?*const mb.IntrinsicDeclaration {
    const binding = fromSpecifier(specifier) orelse return null;
    for (binding.intrinsic_exports) |*intrinsic| {
        if (std.mem.eql(u8, intrinsic.name, export_name)) return intrinsic;
    }
    return null;
}

/// Get the binding for a specific export from a specific module.
pub fn findExport(
    specifier: []const u8,
    func_name: []const u8,
) ?struct { binding: *const ModuleBinding, func: *const mb.FunctionBinding } {
    const binding = fromSpecifier(specifier) orelse return null;
    for (binding.exports) |*f| {
        if (std.mem.eql(u8, f.name, func_name)) {
            return .{ .binding = binding, .func = f };
        }
    }
    return null;
}

// -------------------------------------------------------------------------
// Tests
// -------------------------------------------------------------------------

// Uniqueness of specifiers and function names is enforced at compile time
// by the validateBindings() call above. Only behavioral tests below.

test "fromSpecifier finds known modules" {
    try std.testing.expect(fromSpecifier("zttp:env") != null);
    try std.testing.expect(fromSpecifier("zttp:crypto") != null);
    try std.testing.expect(fromSpecifier("zttp:cache") != null);
    try std.testing.expect(fromSpecifier("zttp:url") != null);
    try std.testing.expect(fromSpecifier("zttp:id") != null);
    try std.testing.expect(fromSpecifier("zttp:sse") != null);
    try std.testing.expect(fromSpecifier("zttp:core") != null);
    try std.testing.expect(fromSpecifier("zttp-ext:math") == null);
    try std.testing.expect(fromSpecifier("zttp:unknown") == null);
}

test "core exports are classified without runtime functions" {
    const core = fromSpecifier("zttp:core") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 0), core.exports.len);
    try std.testing.expectEqual(@as(usize, 1), core.type_exports.len);
    try std.testing.expectEqualStrings("Nominal", core.type_exports[0]);
    try std.testing.expectEqual(@as(usize, 1), core.type_declarations.len);
    try std.testing.expectEqualStrings("Nominal", core.type_declarations[0].name);
    try std.testing.expectEqual(@as(usize, 4), core.intrinsic_exports.len);
    const nominal = findIntrinsic("zttp:core", "nominal") orelse return error.TestExpectedEqual;
    const match = findIntrinsic("zttp:core", "match") orelse return error.TestExpectedEqual;
    const assertion = findIntrinsic("zttp:core", "assert") orelse return error.TestExpectedEqual;
    const patterns = findIntrinsic("zttp:core", "P") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(mb.IntrinsicKind.nominal, nominal.kind);
    try std.testing.expectEqual(mb.IntrinsicKind.match, match.kind);
    try std.testing.expectEqual(mb.IntrinsicKind.assert, assertion.kind);
    try std.testing.expectEqual(mb.IntrinsicKind.pattern_namespace, patterns.kind);
    try std.testing.expect(findExport("zttp:core", "match") == null);

    for (std.enums.values(mb.IntrinsicKind)) |kind| {
        var count: usize = 0;
        for (core.intrinsic_exports) |intrinsic| {
            if (intrinsic.kind == kind) count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

test "findExport finds known module export" {
    const result = findExport("zttp:crypto", "sha256");
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("zttp:crypto", result.?.binding.specifier);
    try std.testing.expectEqual(mb.ReturnKind.string, result.?.func.returns);
}

test "findExport finds result-producing functions" {
    const result = findExport("zttp:auth", "jwtVerify");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(mb.ReturnKind.result, result.?.func.returns);
}

test "findExport finds optional-producing functions" {
    const env_fn = findExport("zttp:env", "env");
    try std.testing.expect(env_fn != null);
    try std.testing.expectEqual(mb.ReturnKind.optional_string, env_fn.?.func.returns);

    const cache_fn = findExport("zttp:cache", "cacheGet");
    try std.testing.expect(cache_fn != null);
    try std.testing.expectEqual(mb.ReturnKind.optional_string, cache_fn.?.func.returns);

    const router_fn = findExport("zttp:router", "routerMatch");
    try std.testing.expect(router_fn != null);
    try std.testing.expectEqual(mb.ReturnKind.optional_object, router_fn.?.func.returns);
}

test "failure_severity annotations on failable functions" {
    // Critical: auth and validation failures. A bad webhook signature is an
    // authentication failure and returns boolean false.
    try std.testing.expectEqual(mb.FailureSeverity.critical, findExport("zttp:auth", "jwtVerify").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.critical, findExport("zttp:auth", "verifyWebhookSignature").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.critical, findExport("zttp:validate", "validateJson").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.critical, findExport("zttp:validate", "validateObject").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.critical, findExport("zttp:validate", "coerceJson").?.func.failure_severity);

    // Expected: cache miss, missing config, route not matched
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:env", "env").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:cache", "cacheGet").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:router", "routerMatch").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:auth", "parseBearer").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:sql", "sqlOne").?.func.failure_severity);
    // cacheSet returns false on bad arguments, a clock error, or capacity
    // exceeded, and a failed write can leave an earlier value in place.
    try std.testing.expectEqual(mb.FailureSeverity.expected, findExport("zttp:cache", "cacheSet").?.func.failure_severity);
    // Upstream: a non-2xx answer from an external endpoint.
    try std.testing.expectEqual(mb.FailureSeverity.upstream, findExport("zttp:fetch", "fetch").?.func.failure_severity);

    // None: functions that always succeed
    try std.testing.expectEqual(mb.FailureSeverity.none, findExport("zttp:crypto", "sha256").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.none, findExport("zttp:url", "urlParse").?.func.failure_severity);
    try std.testing.expectEqual(mb.FailureSeverity.none, findExport("zttp:url", "urlEncode").?.func.failure_severity);
}

fn bindingHasCapability(binding: *const ModuleBinding, capability: mb.ModuleCapability) bool {
    for (binding.required_capabilities) |item| {
        if (item == capability) return true;
    }
    return false;
}

test "module capability annotations cover audited helper-enforced built-ins" {
    const env_binding = fromSpecifier("zttp:env").?;
    try std.testing.expect(bindingHasCapability(env_binding, .env));
    try std.testing.expect(bindingHasCapability(env_binding, .policy_check));

    const crypto_binding = fromSpecifier("zttp:crypto").?;
    try std.testing.expect(bindingHasCapability(crypto_binding, .crypto));

    const auth_binding = fromSpecifier("zttp:auth").?;
    try std.testing.expect(bindingHasCapability(auth_binding, .crypto));
    try std.testing.expect(bindingHasCapability(auth_binding, .clock));

    const id_binding = fromSpecifier("zttp:id").?;
    try std.testing.expect(bindingHasCapability(id_binding, .random));
    try std.testing.expect(bindingHasCapability(id_binding, .clock));

    const log_binding = fromSpecifier("zttp:log").?;
    try std.testing.expect(bindingHasCapability(log_binding, .stderr));
    try std.testing.expect(bindingHasCapability(log_binding, .clock));

    const cache_binding = fromSpecifier("zttp:cache").?;
    try std.testing.expect(bindingHasCapability(cache_binding, .clock));
    try std.testing.expect(bindingHasCapability(cache_binding, .policy_check));

    const sql_binding = fromSpecifier("zttp:sql").?;
    try std.testing.expect(bindingHasCapability(sql_binding, .sqlite));
    try std.testing.expect(bindingHasCapability(sql_binding, .policy_check));

    const ratelimit_binding = fromSpecifier("zttp:ratelimit").?;
    try std.testing.expect(bindingHasCapability(ratelimit_binding, .clock));

    const url_binding = fromSpecifier("zttp:url").?;
    try std.testing.expectEqual(@as(usize, 0), url_binding.required_capabilities.len);
}

test "every in-tree builtin module has a module spec artifact" {
    inline for (builtin_governance_entries) |entry| {
        try std.testing.expect(file_io.fileExists(std.testing.allocator, entry.spec_path));
        const contents = try file_io.readFile(std.testing.allocator, entry.spec_path, 64 * 1024);
        defer std.testing.allocator.free(contents);
        try std.testing.expect(contents.len > 0);
        // The artifact is rendered from the binding, so it names the same specifier.
        try std.testing.expect(std.mem.find(u8, contents, "\"specifier\": \"" ++ entry.specifier ++ "\"") != null);
    }
}

test "governance entries stay aligned with public built-ins" {
    const entries = governanceEntries();
    try std.testing.expectEqual(builtins.len, entries.len);
    try std.testing.expectEqualStrings("zttp:env", entries[0].specifier);
    try std.testing.expectEqualStrings("packages/modules/src/platform/env.zig", entries[0].module_path);
    try std.testing.expectEqualStrings("packages/modules/module-specs/platform/env.json", entries[0].spec_path);
    try std.testing.expectEqualStrings("zttp:sse", entries[entries.len - 2].specifier);
    try std.testing.expectEqualStrings("zttp:core", entries[entries.len - 1].specifier);
}

/// Union `required_capabilities` across every module resolved from
/// `specifiers`. Unknown specifiers (third-party modules not in the linked
/// registry) are silently skipped.
pub fn computeCapabilityMatrix(specifiers: []const []const u8) contract_types.CapabilityMatrix {
    var matrix: contract_types.CapabilityMatrix = .{};
    var seen = @as([module_authorization.capability_count]bool, @splat(false));
    for (specifiers) |spec| {
        const binding = fromSpecifier(spec) orelse continue;
        for (binding.required_capabilities) |c| {
            seen[@backingInt(c)] = true;
        }
    }
    var n: u8 = 0;
    for (std.enums.values(module_authorization.ModuleCapability)) |c| {
        if (seen[@backingInt(c)]) {
            matrix.items[n] = c;
            n += 1;
        }
    }
    matrix.len = n;
    matrix.hash = module_authorization.capabilityHash(matrix.slice());
    return matrix;
}

test "computeCapabilityMatrix unions crypto and auth into canonical set" {
    const specs = [_][]const u8{ "zttp:crypto", "zttp:auth" };
    const matrix = computeCapabilityMatrix(&specs);

    // auth needs crypto + clock, crypto needs crypto. Union = {crypto, clock}.
    // Canonical order is enum-declaration order: clock before crypto.
    try std.testing.expectEqual(@as(u8, 2), matrix.len);
    try std.testing.expectEqual(module_authorization.ModuleCapability.clock, matrix.items[0]);
    try std.testing.expectEqual(module_authorization.ModuleCapability.crypto, matrix.items[1]);

    // Hash is non-zero and deterministic
    try std.testing.expect(!std.mem.allEqual(u8, &matrix.hash, 0));
    const again = computeCapabilityMatrix(&specs);
    try std.testing.expectEqualSlices(u8, &matrix.hash, &again.hash);
}

test "computeCapabilityMatrix is order-independent for hash" {
    const specs_ab = [_][]const u8{ "zttp:crypto", "zttp:auth" };
    const specs_ba = [_][]const u8{ "zttp:auth", "zttp:crypto" };
    const a = computeCapabilityMatrix(&specs_ab);
    const b = computeCapabilityMatrix(&specs_ba);
    try std.testing.expectEqualSlices(u8, &a.hash, &b.hash);
    try std.testing.expectEqual(a.len, b.len);
}

test "computeCapabilityMatrix skips unknown specifiers" {
    const specs = [_][]const u8{ "zttp:crypto", "zttp:does-not-exist" };
    const matrix = computeCapabilityMatrix(&specs);
    try std.testing.expectEqual(@as(u8, 1), matrix.len);
    try std.testing.expectEqual(module_authorization.ModuleCapability.crypto, matrix.items[0]);
}

test "computeCapabilityMatrix empty input has empty len and zero hash-of-empty" {
    const matrix = computeCapabilityMatrix(&.{});
    try std.testing.expectEqual(@as(u8, 0), matrix.len);
    // Hash of an empty canonical list must still be deterministic
    const again = computeCapabilityMatrix(&.{});
    try std.testing.expectEqualSlices(u8, &matrix.hash, &again.hash);
}

test "CapabilityMatrix.has finds present and misses absent" {
    const specs = [_][]const u8{"zttp:log"};
    const matrix = computeCapabilityMatrix(&specs);
    try std.testing.expect(matrix.has(.stderr));
    try std.testing.expect(matrix.has(.clock));
    try std.testing.expect(!matrix.has(.crypto));
}

test "the builder's copy of the zttp:validate keyword list matches the module's" {
    // The build refuses a call that names a schema `zttp:validate` would
    // refuse (ZTS514) by reading `validate_keywords.supported`. A keyword
    // added to the module and not to the copy would make the build refuse a
    // schema that compiles; one removed from the module would let through a
    // schema that does not.
    const module_list = &@import("zttp-modules").security.validate.supported_keywords;
    const builder_list = &@import("zts-base").validate_keywords.supported;
    try std.testing.expectEqual(module_list.len, builder_list.len);
    for (module_list, builder_list) |a, b| try std.testing.expectEqualStrings(a, b);
}

test "semantic descriptors preserve every builtin payload and registration order" {
    try std.testing.expectEqual(@as(usize, 22), metadata.len);
    try std.testing.expectEqual(all.len, metadata.len);
    for (all, metadata) |binding, descriptor| {
        inline for (@typeInfo(descriptors.ModuleDescriptor).@"struct".field_names) |field| {
            if (comptime !std.mem.eql(u8, field, "exports")) {
                try std.testing.expectEqualDeep(@field(binding, field), @field(descriptor, field));
            }
        }
        if (binding.intrinsic_exports.len == 0) {
            try std.testing.expect(binding.exports.len > 0);
        } else {
            try std.testing.expectEqual(@as(usize, 0), binding.exports.len);
        }
        try std.testing.expectEqual(binding.exports.len, descriptor.exports.len);
        for (binding.exports, descriptor.exports) |function, semantic| {
            inline for (@typeInfo(descriptors.FunctionDescriptor).@"struct".field_names) |field| {
                if (comptime std.mem.eql(u8, field, "return_labels") or std.mem.eql(u8, field, "declassifies")) {
                    inline for (@typeInfo(descriptors.LabelSet).@"struct".field_names) |label| {
                        try std.testing.expectEqual(@field(@field(function, field), label), @field(@field(semantic, field), label));
                    }
                } else {
                    try std.testing.expectEqualDeep(@field(function, field), @field(semantic, field));
                }
            }
            const found = findDescriptor(binding.specifier, function.name).?;
            try std.testing.expectEqualStrings(descriptor.specifier, found.module.specifier);
            try std.testing.expectEqualStrings(semantic.name, found.function.name);
        }
    }
    try std.testing.expect(descriptorFromSpecifier("zttp:unknown") == null);
    try std.testing.expect(findDescriptor("zttp:env", "missing") == null);
}

// -------------------------------------------------------------------------
// Argument Immutability Regression Tests & Behavioral Census
// -------------------------------------------------------------------------

const ImmutabilityHarness = struct {
    const context_mod = @import("context.zig");
    const gc_mod = @import("gc.zig");
    const value_mod = @import("value.zig");
    const object_mod = @import("object.zig");
    const dict_mod = @import("dict.zig");
    const bytes_impl = @import("bytes.zig");
    const helpers = @import("builtins/helpers.zig");
    const http = @import("http.zig");
    const util_mod = @import("modules/internal/util.zig");
    const sdk = @import("zttp-sdk");

    const JSValue = value_mod.JSValue;
    const JSObject = object_mod.JSObject;
    const Context = context_mod.Context;

    arena: std.heap.ArenaAllocator,
    gc: gc_mod.GC,
    ctx: *Context,
    fetch_calls: usize = 0,
    tmp_dir: ?std.testing.TmpDir = null,

    fn create() !*ImmutabilityHarness {
        const h = try std.testing.allocator.create(ImmutabilityHarness);
        errdefer std.testing.allocator.destroy(h);
        h.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer h.arena.deinit();
        const allocator = h.arena.allocator();
        h.gc = try gc_mod.GC.init(allocator, .{ .nursery_size = 64 * 1024 });
        errdefer h.gc.deinit();
        h.ctx = try Context.init(allocator, &h.gc, .{});
        h.fetch_calls = 0;
        h.tmp_dir = null;
        http.setCallFunctionCallback(h.ctx, dispatchCallback);
        return h;
    }

    fn destroy(self: *ImmutabilityHarness) void {
        http.clearCallFunctionCallback(self.ctx);
        self.ctx.deinit();
        self.gc.deinit();
        self.arena.deinit();
        if (self.tmp_dir) |*tmp| tmp.cleanup();
        std.testing.allocator.destroy(self);
    }

    fn dispatchCallback(ctx: *Context, func: *JSObject, args: []const JSValue) anyerror!JSValue {
        const data = func.getNativeFunctionData() orelse return error.InvalidFunction;
        return data.func(ctx, JSValue.undefined_val, args);
    }

    fn callExport(self: *ImmutabilityHarness, specifier: []const u8, name: []const u8, args: []const JSValue) !JSValue {
        const found = findExport(specifier, name) orelse return error.ExportNotFound;
        const func = found.func.func orelse return error.MissingNativeFn;
        const caps = found.func.required_capabilities orelse found.binding.required_capabilities;
        const token = mb.pushActiveModuleContext(self.ctx, found.binding.specifier, caps);
        defer mb.popActiveModuleContext(token);
        return func(@ptrCast(self.ctx), JSValue.undefined_val, args);
    }

    fn str(self: *ImmutabilityHarness, text: []const u8) !JSValue {
        return self.ctx.createString(text);
    }

    fn newObj(self: *ImmutabilityHarness) !*JSObject {
        return self.ctx.createObject(null);
    }

    fn setProp(self: *ImmutabilityHarness, obj: *JSObject, key: []const u8, val: JSValue) !void {
        const atom = try self.ctx.atoms.intern(key);
        try obj.setProperty(self.ctx.allocator, self.ctx.hidden_class_pool.?, atom, val);
    }

    fn getProp(self: *ImmutabilityHarness, obj_val: JSValue, key: []const u8) !?JSValue {
        if (!obj_val.isObject()) return null;
        const obj = JSObject.fromValue(obj_val);
        const atom = try self.ctx.atoms.intern(key);
        return obj.getProperty(self.ctx.hidden_class_pool.?, atom);
    }

    fn newArr(self: *ImmutabilityHarness, items: []const JSValue) !*JSObject {
        const arr = helpers.createArrayWithPrototype(self.ctx) orelse return error.OutOfMemory;
        for (items, 0..) |item, i| try arr.setIndex(self.ctx.allocator, @intCast(i), item);
        return arr;
    }

    fn makeNativeFn(self: *ImmutabilityHarness, f: object_mod.NativeFn) !JSValue {
        const fn_obj = try JSObject.createNativeFunction(
            self.ctx.allocator,
            self.ctx.hidden_class_pool.?,
            self.ctx.root_class_idx,
            f,
            .map,
            1,
        );
        return fn_obj.toValue();
    }

    fn resultIsOk(val: JSValue) bool {
        if (!val.isObject()) return false;
        const obj = JSObject.fromValue(val);
        if (obj.class_id != .result) return false;
        return obj.inline_slots[JSObject.Slots.RESULT_IS_OK].isTrue();
    }

    fn resultPayload(val: JSValue) JSValue {
        return JSObject.fromValue(val).inline_slots[JSObject.Slots.RESULT_VALUE];
    }

    fn snapshotValue(self: *ImmutabilityHarness, allocator: std.mem.Allocator, val: JSValue) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.writeSnapshot(allocator, &out, val, 0);
        return out.toOwnedSlice(allocator);
    }

    fn writeSnapshot(
        self: *ImmutabilityHarness,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        val: JSValue,
        depth: usize,
    ) !void {
        if (depth > 32) return error.SnapshotDepthExceeded;
        if (val.isUndefined()) {
            try out.appendSlice(allocator, "undef");
        } else if (val.isNull()) {
            try out.appendSlice(allocator, "null");
        } else if (val.isTrue()) {
            try out.appendSlice(allocator, "bool:true");
        } else if (val.isFalse()) {
            try out.appendSlice(allocator, "bool:false");
        } else if (val.isInt()) {
            try out.print(allocator, "int:{d}", .{val.getInt()});
        } else if (val.isFloat64()) {
            const bits: u64 = @bitCast(val.getFloat64());
            try out.print(allocator, "float:{x}", .{bits});
        } else if (helpers.getStringDataCtx(val, self.ctx)) |s| {
            try out.print(allocator, "str:{d}:{s}", .{ s.len, s });
        } else if (val.isObject()) {
            const obj = JSObject.fromValue(val);
            switch (obj.class_id) {
                .bytes => {
                    const raw = bytes_impl.data(obj);
                    try out.print(allocator, "bytes:{d}:", .{raw.len});
                    for (raw) |b| try out.print(allocator, "{x:0>2}", .{b});
                },
                .dict => {
                    const n = dict_mod.count(obj);
                    try out.print(allocator, "dict:{d}:[", .{n});
                    var i: u32 = 0;
                    while (i < n) : (i += 1) {
                        if (i > 0) try out.append(allocator, ',');
                        try self.writeSnapshot(allocator, out, dict_mod.keyAt(obj, i), depth + 1);
                        try out.append(allocator, '=');
                        try self.writeSnapshot(allocator, out, dict_mod.valueAt(obj, i), depth + 1);
                    }
                    try out.append(allocator, ']');
                },
                .result => {
                    try out.appendSlice(allocator, "result(");
                    try self.writeSnapshot(allocator, out, obj.inline_slots[JSObject.Slots.RESULT_IS_OK], depth + 1);
                    try out.append(allocator, ',');
                    try self.writeSnapshot(allocator, out, obj.inline_slots[JSObject.Slots.RESULT_VALUE], depth + 1);
                    try out.append(allocator, ',');
                    try self.writeSnapshot(allocator, out, obj.inline_slots[JSObject.Slots.RESULT_ERROR_FIELD], depth + 1);
                    try out.append(allocator, ')');
                },
                .array => {
                    const len = obj.getArrayLength();
                    try out.print(allocator, "arr:{d}:[", .{len});
                    var i: u32 = 0;
                    while (i < len) : (i += 1) {
                        if (i > 0) try out.append(allocator, ',');
                        try self.writeSnapshot(allocator, out, obj.getIndex(i) orelse JSValue.undefined_val, depth + 1);
                    }
                    try out.append(allocator, ']');
                },
                .function => {
                    try out.print(allocator, "fn:{x}", .{@intFromPtr(obj)});
                },
                else => {
                    const pool = self.ctx.hidden_class_pool.?;
                    const atoms = try obj.getOwnEnumerableKeys(allocator, pool);
                    defer allocator.free(atoms);
                    try out.print(allocator, "obj:{d}:{{", .{atoms.len});
                    for (atoms, 0..) |atom, i| {
                        if (i > 0) try out.append(allocator, ',');
                        const key_name = util_mod.atomToString(atom, &self.ctx.atoms) orelse "<atom>";
                        try out.print(allocator, "{s}=", .{key_name});
                        const prop_val = obj.getProperty(pool, atom) orelse JSValue.undefined_val;
                        try self.writeSnapshot(allocator, out, prop_val, depth + 1);
                    }
                    try out.append(allocator, '}');
                },
            }
        } else {
            try out.print(allocator, "raw:{x}", .{val.raw});
        }
    }

    fn cbReturnFortyTwo(_: *anyopaque, _: JSValue, _: []const JSValue) anyerror!JSValue {
        return JSValue.fromInt(42);
    }

    fn cbReturnFalse(_: *anyopaque, _: JSValue, _: []const JSValue) anyerror!JSValue {
        return JSValue.false_val;
    }

    fn cbReturnOk(_: *anyopaque, _: JSValue, _: []const JSValue) anyerror!JSValue {
        return JSValue.fromInt(99);
    }

    fn cbReturnResultOk(ctx_ptr: *anyopaque, _: JSValue, _: []const JSValue) anyerror!JSValue {
        const ctx = util_mod.castContext(ctx_ptr);
        return helpers.createResultOk(ctx, JSValue.fromInt(99));
    }

    fn stubFetchCall(runtime_ptr: *anyopaque, ctx: *Context, _: []const JSValue) anyerror!JSValue {
        const h: *ImmutabilityHarness = @ptrCast(@alignCast(runtime_ptr));
        h.fetch_calls += 1;
        const resp = try ctx.createObject(null);
        const ok_atom = try ctx.atoms.intern("ok");
        const status_atom = try ctx.atoms.intern("status");
        const ok_val = if (h.fetch_calls == 1) JSValue.false_val else JSValue.true_val;
        const status_val = if (h.fetch_calls == 1) JSValue.fromInt(503) else JSValue.fromInt(200);
        try resp.setProperty(ctx.allocator, ctx.hidden_class_pool.?, ok_atom, ok_val);
        try resp.setProperty(ctx.allocator, ctx.hidden_class_pool.?, status_atom, status_val);
        return resp.toValue();
    }

    fn stubFetchRefuse(_: *anyopaque, ctx: *Context, _: []const u8, _: []const u8) anyerror!JSValue {
        const resp = try ctx.createObject(null);
        const ok_atom = try ctx.atoms.intern("ok");
        const status_atom = try ctx.atoms.intern("status");
        try resp.setProperty(ctx.allocator, ctx.hidden_class_pool.?, ok_atom, JSValue.false_val);
        try resp.setProperty(ctx.allocator, ctx.hidden_class_pool.?, status_atom, JSValue.fromInt(599));
        return resp.toValue();
    }

    fn buildCoerciveInput(self: *ImmutabilityHarness) !JSValue {
        const nested = try self.newObj();
        try self.setProp(nested, "score", try self.str("3.5"));
        try self.setProp(nested, "keep", try self.str("yes"));

        const items = try self.newArr(&.{ try self.str("10"), try self.str("20") });

        const root = try self.newObj();
        try self.setProp(root, "page", try self.str("42"));
        try self.setProp(root, "active", try self.str("true"));
        try self.setProp(root, "label", JSValue.fromInt(7));
        try self.setProp(root, "nested", nested.toValue());
        try self.setProp(root, "items", items.toValue());
        try self.setProp(root, "extra", try self.str("untouched"));
        return root.toValue();
    }

    fn buildAlreadyTypedInput(self: *ImmutabilityHarness) !JSValue {
        const nested = try self.newObj();
        try self.setProp(nested, "score", JSValue.fromFloat(3.5));
        try self.setProp(nested, "keep", try self.str("yes"));

        const items = try self.newArr(&.{ JSValue.fromInt(10), JSValue.fromInt(20) });

        const root = try self.newObj();
        try self.setProp(root, "page", JSValue.fromInt(42));
        try self.setProp(root, "active", JSValue.true_val);
        try self.setProp(root, "label", try self.str("7"));
        try self.setProp(root, "nested", nested.toValue());
        try self.setProp(root, "items", items.toValue());
        try self.setProp(root, "extra", try self.str("untouched"));
        return root.toValue();
    }

    fn registerCoerciveSchema(self: *ImmutabilityHarness, name: []const u8) !void {
        const schema_json =
            \\{"type":"object","required":["page","active","label","nested","items"],"properties":{"page":{"type":"integer","minimum":1},"active":{"type":"boolean"},"label":{"type":"string"},"nested":{"type":"object","required":["score"],"properties":{"score":{"type":"number"}}},"items":{"type":"array","items":{"type":"integer"}}}}
        ;
        const compiled = try self.callExport("zttp:validate", "schemaCompile", &.{ try self.str(name), try self.str(schema_json) });
        try std.testing.expect(compiled.isTrue());
    }

    fn buildSampleDict(self: *ImmutabilityHarness) !JSValue {
        const inner = try self.newObj();
        try self.setProp(inner, "x", JSValue.fromInt(1));
        const arr = try self.newArr(&.{JSValue.fromInt(2)});
        const d0 = try dict_mod.empty(self.ctx);
        const d1 = try dict_mod.set(self.ctx, d0, try self.str("a"), inner.toValue());
        const d2 = try dict_mod.set(self.ctx, d1, try self.str("b"), arr.toValue());
        return d2.toValue();
    }

    fn callLogMuted(self: *ImmutabilityHarness, export_name: []const u8, fields: JSValue) !JSValue {
        const saved_stderr = std.c.dup(std.posix.STDERR_FILENO);
        if (saved_stderr < 0) return error.DupFailed;
        defer _ = std.c.close(saved_stderr);
        const dev_null = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        if (dev_null < 0) return error.OpenDevNullFailed;
        defer _ = std.c.close(dev_null);
        if (std.c.dup2(dev_null, std.posix.STDERR_FILENO) < 0) return error.Dup2Failed;
        defer _ = std.c.dup2(saved_stderr, std.posix.STDERR_FILENO);
        return self.callExport("zttp:log", export_name, &.{ try self.str("census"), fields });
    }
};

test "URL and form fields decode only complete pairs of hex digits" {
    const h = try ImmutabilityHarness.create();
    defer h.destroy();
    const query = try h.str("k=%+A|%-0|%2B|%XY|a+b%20c|%A|%");
    const expected = "% A|%-0|+|%XY|a b c|%A|%";
    const name = try h.str("escaped_field");
    const schema = try h.str(
        \\{"type":"object","properties":{"k":{"type":"string"}}}
    );
    try std.testing.expect((try h.callExport("zttp:validate", "schemaCompile", &.{ name, schema })).isTrue());
    const form = try h.callExport("zttp:decode", "decodeForm", &.{ name, query });
    try std.testing.expect(ImmutabilityHarness.resultIsOk(form));
    const field = (try h.getProp(ImmutabilityHarness.resultPayload(form), "k")) orelse return error.MissingField;
    try std.testing.expectEqualStrings(expected, field.stringBytes() orelse return error.ExpectedString);

    const params = try h.callExport("zttp:url", "urlSearchParams", &.{query});
    const param = (try h.getProp(params, "k")) orelse return error.MissingField;
    try std.testing.expectEqualStrings(expected, param.stringBytes() orelse return error.ExpectedString);
}

test "urlSearchParams returns a complete query or reports allocation failure" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        const h = try ImmutabilityHarness.create();
        defer h.destroy();
        const query = try h.str("first=one&second=two");
        const allocator = h.ctx.allocator;
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        h.ctx.allocator = failing.allocator();
        defer h.ctx.allocator = allocator;

        const result = h.callExport("zttp:url", "urlSearchParams", &.{query});
        if (failing.has_induced_failure) {
            try std.testing.expectError(error.OutOfMemory, result);
            continue;
        }
        const params = try result;
        const first = (try h.getProp(params, "first")) orelse return error.MissingField;
        const second = (try h.getProp(params, "second")) orelse return error.MissingField;
        try std.testing.expectEqualStrings("one", first.stringBytes() orelse return error.ExpectedString);
        try std.testing.expectEqualStrings("two", second.stringBytes() orelse return error.ExpectedString);
        break;
    }
}

test "urlParse reports a parameter it cannot store" {
    const h = try ImmutabilityHarness.create();
    defer h.destroy();
    // Register every property name except the second query key.
    _ = try h.callExport("zttp:url", "urlParse", &.{try h.str("/?first=one")});
    h.ctx.atoms.next_id = 0xFFFE;
    const url = try h.str("/?first=one&freshField=two");
    try std.testing.expectError(error.RuntimeFailure, h.callExport("zttp:url", "urlParse", &.{url}));
}

test "snapshot oracle detects object, array, and nested mutations" {
    const h = try ImmutabilityHarness.create();
    defer h.destroy();

    const input = try h.buildCoerciveInput();
    const before = try h.snapshotValue(std.testing.allocator, input);
    defer std.testing.allocator.free(before);

    // Mutating a top-level field from string "42" to int 42 must change the snapshot.
    try h.setProp(ImmutabilityHarness.JSObject.fromValue(input), "page", ImmutabilityHarness.JSValue.fromInt(42));
    const after_top = try h.snapshotValue(std.testing.allocator, input);
    defer std.testing.allocator.free(after_top);
    try std.testing.expect(!std.mem.eql(u8, before, after_top));

    // Mutating a nested array element must change the snapshot.
    const arr_val = (try h.getProp(input, "items")).?;
    try ImmutabilityHarness.JSObject.fromValue(arr_val).setIndex(h.ctx.allocator, 0, ImmutabilityHarness.JSValue.fromInt(10));
    const after_arr = try h.snapshotValue(std.testing.allocator, input);
    defer std.testing.allocator.free(after_arr);
    try std.testing.expect(!std.mem.eql(u8, after_top, after_arr));
}

test "validate.coerceValue and decodeQuery never mutate caller objects or arrays" {
    const h = try ImmutabilityHarness.create();
    defer h.destroy();
    try h.registerCoerciveSchema("query_nested");

    // 1. decodeQuery with full object + nested object + array coercion preserves caller input.
    {
        const input = try h.buildCoerciveInput();
        const before = try h.snapshotValue(std.testing.allocator, input);
        defer std.testing.allocator.free(before);

        const res = try h.callExport("zttp:decode", "decodeQuery", &.{ try h.str("query_nested"), input });
        try std.testing.expect(ImmutabilityHarness.resultIsOk(res));

        const coerced = ImmutabilityHarness.resultPayload(res);
        try std.testing.expectEqual(@as(i32, 42), (try h.getProp(coerced, "page")).?.getInt());
        try std.testing.expect((try h.getProp(coerced, "active")).?.isTrue());
        try std.testing.expectEqualStrings("7", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(coerced, "label")).?, h.ctx).?);
        try std.testing.expectEqualStrings("untouched", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(coerced, "extra")).?, h.ctx).?);

        const coerced_nested = (try h.getProp(coerced, "nested")).?;
        try std.testing.expectEqual(@as(f64, 3.5), (try h.getProp(coerced_nested, "score")).?.getFloat64());
        try std.testing.expectEqualStrings("yes", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(coerced_nested, "keep")).?, h.ctx).?);

        const coerced_items = ImmutabilityHarness.JSObject.fromValue((try h.getProp(coerced, "items")).?);
        try std.testing.expectEqual(@as(u32, 2), coerced_items.getArrayLength());
        try std.testing.expectEqual(@as(i32, 10), coerced_items.getIndex(0).?.getInt());
        try std.testing.expectEqual(@as(i32, 20), coerced_items.getIndex(1).?.getInt());

        const after = try h.snapshotValue(std.testing.allocator, input);
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expectEqualStrings("42", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(input, "page")).?, h.ctx).?);
        try std.testing.expectEqualStrings("true", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(input, "active")).?, h.ctx).?);
        try std.testing.expectEqual(@as(i32, 7), (try h.getProp(input, "label")).?.getInt());
    }

    // 2. Partial coercion followed by validation failure still leaves caller input untouched.
    {
        const bad_input = try h.buildCoerciveInput();
        try h.setProp(ImmutabilityHarness.JSObject.fromValue(bad_input), "active", try h.str("not-a-bool"));
        const before = try h.snapshotValue(std.testing.allocator, bad_input);
        defer std.testing.allocator.free(before);

        const res = try h.callExport("zttp:decode", "decodeQuery", &.{ try h.str("query_nested"), bad_input });
        try std.testing.expect(!ImmutabilityHarness.resultIsOk(res));

        const after = try h.snapshotValue(std.testing.allocator, bad_input);
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    // 3. Direct validate.decodeObject(..., coerce=true) is itself copy-on-write without decode.zig cloning.
    {
        const input = try h.buildCoerciveInput();
        const before = try h.snapshotValue(std.testing.allocator, input);
        defer std.testing.allocator.free(before);

        const token = mb.pushActiveModuleContext(h.ctx, "zttp:validate", &.{});
        defer mb.popActiveModuleContext(token);
        const handle: *ImmutabilityHarness.sdk.ModuleHandle = @ptrCast(h.ctx);
        const sdk_res = try modules.security.validate.decodeObject(handle, "query_nested", adapter.sdkValue(input), true);
        const res: ImmutabilityHarness.JSValue = @bitCast(sdk_res);
        try std.testing.expect(ImmutabilityHarness.resultIsOk(res));

        const coerced = ImmutabilityHarness.resultPayload(res);
        try std.testing.expectEqual(@as(i32, 42), (try h.getProp(coerced, "page")).?.getInt());

        const after = try h.snapshotValue(std.testing.allocator, input);
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }

    // 4. Copy-on-write allocates no clone when input already matches schema types, and validateObject does not mutate.
    {
        const already_typed = try h.buildAlreadyTypedInput();
        const before = try h.snapshotValue(std.testing.allocator, already_typed);
        defer std.testing.allocator.free(before);

        const vres = try h.callExport("zttp:validate", "validateObject", &.{ try h.str("query_nested"), already_typed });
        try std.testing.expect(ImmutabilityHarness.resultIsOk(vres));

        const token = mb.pushActiveModuleContext(h.ctx, "zttp:validate", &.{});
        defer mb.popActiveModuleContext(token);
        const handle: *ImmutabilityHarness.sdk.ModuleHandle = @ptrCast(h.ctx);
        const cres: ImmutabilityHarness.JSValue = @bitCast(try modules.security.validate.decodeObject(handle, "query_nested", adapter.sdkValue(already_typed), true));
        try std.testing.expect(ImmutabilityHarness.resultIsOk(cres));
        try std.testing.expectEqual(already_typed.raw, ImmutabilityHarness.resultPayload(cres).raw);

        const after = try h.snapshotValue(std.testing.allocator, already_typed);
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

const ImmutabilityProbeFn = *const fn (*ImmutabilityHarness) anyerror!void;

const ImmutabilityCensusRow = struct {
    specifier: []const u8,
    name: []const u8,
    coverage: union(enum) {
        probe: ImmutabilityProbeFn,
        no_mutable_container_arg: []const u8,
    },
};

fn paramKindAcceptsMutableContainer(kind: mb.ReturnKind) bool {
    return switch (kind) {
        .object, .optional_object, .unknown, .dict, .result, .result_list, .result_fn => true,
        .string, .optional_string, .number, .optional_number, .boolean, .bytes, .undefined => false,
    };
}

fn expectArgsUnchanged(
    h: *ImmutabilityHarness,
    specifier: []const u8,
    name: []const u8,
    args: []const ImmutabilityHarness.JSValue,
    watched_indices: []const usize,
) !ImmutabilityHarness.JSValue {
    const allocator = std.testing.allocator;
    const before = try allocator.alloc([]u8, watched_indices.len);
    var built: usize = 0;
    defer {
        for (before[0..built]) |snap| allocator.free(snap);
        allocator.free(before);
    }
    for (watched_indices, 0..) |idx, i| {
        before[i] = try h.snapshotValue(allocator, args[idx]);
        built += 1;
    }

    const res = try h.callExport(specifier, name, args);

    for (watched_indices, 0..) |idx, i| {
        const after = try h.snapshotValue(allocator, args[idx]);
        defer allocator.free(after);
        try std.testing.expectEqualStrings(before[i], after);
    }
    return res;
}

fn probeBytesFromOctets(h: *ImmutabilityHarness) !void {
    const arr = try h.newArr(&.{ ImmutabilityHarness.JSValue.fromInt(65), ImmutabilityHarness.JSValue.fromInt(66), ImmutabilityHarness.JSValue.fromInt(67) });
    const res = try expectArgsUnchanged(h, "zttp:bytes", "bytesFromOctets", &.{arr.toValue()}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    const b = ImmutabilityHarness.bytes_impl.asBytes(ImmutabilityHarness.resultPayload(res)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ABC", ImmutabilityHarness.bytes_impl.data(b));
}

fn probeConcatBytes(h: *ImmutabilityHarness) !void {
    const b1 = try ImmutabilityHarness.bytes_impl.fromSlice(h.ctx, "ab");
    const b2 = try ImmutabilityHarness.bytes_impl.fromSlice(h.ctx, "cd");
    const arr = try h.newArr(&.{ b1.toValue(), b2.toValue() });
    const res = try expectArgsUnchanged(h, "zttp:bytes", "concatBytes", &.{arr.toValue()}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    const out = ImmutabilityHarness.bytes_impl.asBytes(ImmutabilityHarness.resultPayload(res)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("abcd", ImmutabilityHarness.bytes_impl.data(out));
}

fn probeDictFromEntries(h: *ImmutabilityHarness) !void {
    const obj = try h.newObj();
    try h.setProp(obj, "k", try h.str("1"));
    const inner_arr = try h.newArr(&.{ ImmutabilityHarness.JSValue.fromInt(1), ImmutabilityHarness.JSValue.fromInt(2) });
    const e1 = try h.newArr(&.{ try h.str("a"), obj.toValue() });
    const e2 = try h.newArr(&.{ try h.str("b"), inner_arr.toValue() });
    const entries = try h.newArr(&.{ e1.toValue(), e2.toValue() });
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictFromEntries", &.{entries.toValue()}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    const d = ImmutabilityHarness.dict_mod.asDict(ImmutabilityHarness.resultPayload(res)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), ImmutabilityHarness.dict_mod.count(d));
}

fn probeDictGet(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictGet", &.{ d, try h.str("a") }, &.{0});
    try std.testing.expectEqual(@as(i32, 1), (try h.getProp(res, "x")).?.getInt());
}

fn probeDictSet(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const val = try h.newObj();
    try h.setProp(val, "y", try h.str("2"));
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictSet", &.{ d, try h.str("c"), val.toValue() }, &.{ 0, 2 });
    const out = ImmutabilityHarness.dict_mod.asDict(res) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 3), ImmutabilityHarness.dict_mod.count(out));
}

fn probeDictRemove(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictRemove", &.{ d, try h.str("a") }, &.{0});
    const out = ImmutabilityHarness.dict_mod.asDict(res) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), ImmutabilityHarness.dict_mod.count(out));
}

fn probeDictHas(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictHas", &.{ d, try h.str("a") }, &.{0});
    try std.testing.expect(res.isTrue());
}

fn probeDictEntries(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictEntries", &.{d}, &.{0});
    try std.testing.expectEqual(@as(u32, 2), ImmutabilityHarness.JSObject.fromValue(res).getArrayLength());
}

fn probeDictMapValues(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnFortyTwo);
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictMapValues", &.{ d, cb }, &.{0});
    const out = ImmutabilityHarness.dict_mod.asDict(res) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), ImmutabilityHarness.dict_mod.count(out));
}

fn probeDictFilter(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnFalse);
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictFilter", &.{ d, cb }, &.{0});
    const out = ImmutabilityHarness.dict_mod.asDict(res) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), ImmutabilityHarness.dict_mod.count(out));
}

fn probeDictFold(h: *ImmutabilityHarness) !void {
    const d = try h.buildSampleDict();
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnFortyTwo);
    const init_obj = try h.newObj();
    try h.setProp(init_obj, "acc", ImmutabilityHarness.JSValue.fromInt(0));
    const res = try expectArgsUnchanged(h, "zttp:collections", "dictFold", &.{ d, cb, init_obj.toValue() }, &.{ 0, 2 });
    try std.testing.expectEqual(@as(i32, 42), res.getInt());
}

fn probeStringifyJson(h: *ImmutabilityHarness) !void {
    const input = try h.buildCoerciveInput();
    const res = try expectArgsUnchanged(h, "zttp:json", "stringifyJson", &.{input}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
}

fn probeResultOk(h: *ImmutabilityHarness) !void {
    const payload_obj = try h.buildCoerciveInput();
    const res = try expectArgsUnchanged(h, "zttp:result", "ok", &.{payload_obj}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
}

fn probeResultErr(h: *ImmutabilityHarness) !void {
    const err_obj = try h.buildCoerciveInput();
    const res = try expectArgsUnchanged(h, "zttp:result", "err", &.{err_obj}, &.{0});
    try std.testing.expect(!ImmutabilityHarness.resultIsOk(res));
}

fn probeMapResult(h: *ImmutabilityHarness) !void {
    const payload_obj = try h.buildCoerciveInput();
    const r = ImmutabilityHarness.helpers.createResultOk(h.ctx, payload_obj);
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnOk);
    const res = try expectArgsUnchanged(h, "zttp:result", "mapResult", &.{ r, cb }, &.{0});
    try std.testing.expectEqual(@as(i32, 99), ImmutabilityHarness.resultPayload(res).getInt());
}

fn probeMapError(h: *ImmutabilityHarness) !void {
    const err_obj = try h.buildCoerciveInput();
    const r = ImmutabilityHarness.helpers.createResultErr(h.ctx, err_obj);
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnOk);
    const res = try expectArgsUnchanged(h, "zttp:result", "mapError", &.{ r, cb }, &.{0});
    try std.testing.expect(!ImmutabilityHarness.resultIsOk(res));
    try std.testing.expectEqual(@as(i32, 99), ImmutabilityHarness.resultPayload(res).getInt());
}

fn probeAndThen(h: *ImmutabilityHarness) !void {
    const payload_obj = try h.buildCoerciveInput();
    const r = ImmutabilityHarness.helpers.createResultOk(h.ctx, payload_obj);
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnResultOk);
    const res = try expectArgsUnchanged(h, "zttp:result", "andThen", &.{ r, cb }, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    try std.testing.expectEqual(@as(i32, 99), ImmutabilityHarness.resultPayload(res).getInt());
}

fn probeOrElse(h: *ImmutabilityHarness) !void {
    const err_obj = try h.buildCoerciveInput();
    const r = ImmutabilityHarness.helpers.createResultErr(h.ctx, err_obj);
    const cb = try h.makeNativeFn(ImmutabilityHarness.cbReturnResultOk);
    const res = try expectArgsUnchanged(h, "zttp:result", "orElse", &.{ r, cb }, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    try std.testing.expectEqual(@as(i32, 99), ImmutabilityHarness.resultPayload(res).getInt());
}

fn probeUnwrapOr(h: *ImmutabilityHarness) !void {
    const err_obj = try h.newObj();
    try h.setProp(err_obj, "reason", try h.str("fail"));
    const r = ImmutabilityHarness.helpers.createResultErr(h.ctx, err_obj.toValue());
    const fallback = try h.buildCoerciveInput();
    const res = try expectArgsUnchanged(h, "zttp:result", "unwrapOr", &.{ r, fallback }, &.{ 0, 1 });
    try std.testing.expectEqual(fallback.raw, res.raw);
}

fn probeCollectAll(h: *ImmutabilityHarness) !void {
    const o1 = try h.newObj();
    try h.setProp(o1, "a", ImmutabilityHarness.JSValue.fromInt(1));
    const o2 = try h.newObj();
    try h.setProp(o2, "b", ImmutabilityHarness.JSValue.fromInt(2));
    const list = try h.newArr(&.{
        ImmutabilityHarness.helpers.createResultOk(h.ctx, o1.toValue()),
        ImmutabilityHarness.helpers.createResultOk(h.ctx, o2.toValue()),
    });
    const res = try expectArgsUnchanged(h, "zttp:result", "collectAll", &.{list.toValue()}, &.{0});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
}

fn setupSqlForCensus(h: *ImmutabilityHarness) !void {
    if (h.tmp_dir == null) h.tmp_dir = std.testing.tmpDir(.{});
    const root_z = try std.Io.Dir.realPathFileAlloc(h.tmp_dir.?.dir, std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root_z);
    const db_path = try std.fs.path.join(std.testing.allocator, &.{ root_z, "census.sqlite" });
    defer std.testing.allocator.free(db_path);
    try sql_mod.installStore(h.ctx, db_path);
    try std.testing.expect((try h.callExport("zttp:sql", "sql", &.{ try h.str("create"), try h.str("CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, name TEXT)") })).isTrue());
    try std.testing.expect((try h.callExport("zttp:sql", "sql", &.{ try h.str("insert"), try h.str("INSERT OR REPLACE INTO items (id, name) VALUES (:id, :name)") })).isTrue());
    try std.testing.expect((try h.callExport("zttp:sql", "sql", &.{ try h.str("get_one"), try h.str("SELECT id, name FROM items WHERE id = :id") })).isTrue());
    try std.testing.expect((try h.callExport("zttp:sql", "sql", &.{ try h.str("get_many"), try h.str("SELECT id, name FROM items WHERE id >= :min_id") })).isTrue());
    const empty_params = try h.newObj();
    _ = try h.callExport("zttp:sql", "sqlExec", &.{ try h.str("create"), empty_params.toValue() });
}

fn probeSqlExec(h: *ImmutabilityHarness) !void {
    try setupSqlForCensus(h);
    const params = try h.newObj();
    try h.setProp(params, "id", ImmutabilityHarness.JSValue.fromInt(1));
    try h.setProp(params, "name", try h.str("alpha"));
    const res = try expectArgsUnchanged(h, "zttp:sql", "sqlExec", &.{ try h.str("insert"), params.toValue() }, &.{1});
    try std.testing.expectEqual(@as(i32, 1), (try h.getProp(res, "rowsAffected")).?.getInt());
}

fn probeSqlOne(h: *ImmutabilityHarness) !void {
    try probeSqlExec(h);
    const params = try h.newObj();
    try h.setProp(params, "id", ImmutabilityHarness.JSValue.fromInt(1));
    const res = try expectArgsUnchanged(h, "zttp:sql", "sqlOne", &.{ try h.str("get_one"), params.toValue() }, &.{1});
    try std.testing.expectEqualStrings("alpha", ImmutabilityHarness.helpers.getStringDataCtx((try h.getProp(res, "name")).?, h.ctx).?);
}

fn probeSqlMany(h: *ImmutabilityHarness) !void {
    try probeSqlExec(h);
    const params = try h.newObj();
    try h.setProp(params, "min_id", ImmutabilityHarness.JSValue.fromInt(1));
    const res = try expectArgsUnchanged(h, "zttp:sql", "sqlMany", &.{ try h.str("get_many"), params.toValue() }, &.{1});
    try std.testing.expectEqual(@as(u32, 1), ImmutabilityHarness.JSObject.fromValue(res).getArrayLength());
}

fn probeSetCookie(h: *ImmutabilityHarness) !void {
    const opts = try h.newObj();
    try h.setProp(opts, "path", try h.str("/"));
    try h.setProp(opts, "domain", try h.str("example.com"));
    try h.setProp(opts, "maxAge", ImmutabilityHarness.JSValue.fromInt(3600));
    try h.setProp(opts, "httpOnly", ImmutabilityHarness.JSValue.true_val);
    try h.setProp(opts, "secure", ImmutabilityHarness.JSValue.true_val);
    try h.setProp(opts, "sameSite", try h.str("Strict"));
    const res = try expectArgsUnchanged(h, "zttp:http", "setCookie", &.{ try h.str("sid"), try h.str("abc"), opts.toValue() }, &.{2});
    try std.testing.expect(ImmutabilityHarness.helpers.getStringDataCtx(res, h.ctx) != null);
}

fn probeCors(h: *ImmutabilityHarness) !void {
    const origins = try h.newArr(&.{try h.str("https://example.com")});
    const methods = try h.newArr(&.{ try h.str("GET"), try h.str("POST") });
    const headers = try h.newArr(&.{try h.str("Content-Type")});
    const opts = try h.newObj();
    try h.setProp(opts, "origins", origins.toValue());
    try h.setProp(opts, "methods", methods.toValue());
    try h.setProp(opts, "headers", headers.toValue());
    try h.setProp(opts, "credentials", ImmutabilityHarness.JSValue.true_val);
    try h.setProp(opts, "maxAge", ImmutabilityHarness.JSValue.fromInt(600));
    const res = try expectArgsUnchanged(h, "zttp:http", "cors", &.{ try h.str("https://example.com"), opts.toValue() }, &.{1});
    try std.testing.expect(res.isObject());
}

fn probeRouterMatch(h: *ImmutabilityHarness) !void {
    const routes = try h.newObj();
    const handler_fn = try h.makeNativeFn(ImmutabilityHarness.cbReturnFortyTwo);
    try h.setProp(routes, "GET /items/:id", handler_fn);
    const req = try h.newObj();
    try h.setProp(req, "method", try h.str("GET"));
    try h.setProp(req, "url", try h.str("/items/42?sort=asc"));
    const res = try expectArgsUnchanged(h, "zttp:router", "routerMatch", &.{ routes.toValue(), req.toValue() }, &.{ 0, 1 });
    try std.testing.expect(res.isObject());
}

fn probeFetch(h: *ImmutabilityHarness) !void {
    h.fetch_calls = 0;
    try fetch_mod.installState(h.ctx, @ptrCast(h), ImmutabilityHarness.stubFetchCall, ImmutabilityHarness.stubFetchRefuse);
    const headers = try h.newObj();
    try h.setProp(headers, "x-req", try h.str("1"));
    const init = try h.newObj();
    try h.setProp(init, "method", try h.str("POST"));
    try h.setProp(init, "headers", headers.toValue());
    try h.setProp(init, "body", try h.str("hello"));
    const res = try expectArgsUnchanged(h, "zttp:fetch", "fetch", &.{ try h.str("https://example.com/api"), init.toValue() }, &.{1});
    try std.testing.expect(res.isObject());
}

fn probeFetchWithRetry(h: *ImmutabilityHarness) !void {
    h.fetch_calls = 0;
    try fetch_mod.installState(h.ctx, @ptrCast(h), ImmutabilityHarness.stubFetchCall, ImmutabilityHarness.stubFetchRefuse);
    const headers = try h.newObj();
    try h.setProp(headers, "x-req", try h.str("1"));
    const init = try h.newObj();
    try h.setProp(init, "method", try h.str("GET"));
    try h.setProp(init, "headers", headers.toValue());
    const retry_on = try h.newArr(&.{ ImmutabilityHarness.JSValue.fromInt(503), ImmutabilityHarness.JSValue.fromInt(429) });
    const retry_opts = try h.newObj();
    try h.setProp(retry_opts, "maxRetries", ImmutabilityHarness.JSValue.fromInt(2));
    try h.setProp(retry_opts, "baseDelayMs", ImmutabilityHarness.JSValue.fromInt(0));
    try h.setProp(retry_opts, "maxDelayMs", ImmutabilityHarness.JSValue.fromInt(0));
    try h.setProp(retry_opts, "retryOn", retry_on.toValue());
    const res = try expectArgsUnchanged(
        h,
        "zttp:fetch",
        "fetchWithRetry",
        &.{ try h.str("https://example.com/api"), init.toValue(), retry_opts.toValue() },
        &.{ 1, 2 },
    );
    try std.testing.expectEqual(@as(i32, 200), (try h.getProp(res, "status")).?.getInt());
}

fn probeSseEvents(h: *ImmutabilityHarness) !void {
    const bounds = try h.newObj();
    try h.setProp(bounds, "maxBodyBytes", ImmutabilityHarness.JSValue.fromInt(1024));
    try h.setProp(bounds, "maxBlockBytes", ImmutabilityHarness.JSValue.fromInt(256));
    try h.setProp(bounds, "maxEvents", ImmutabilityHarness.JSValue.fromInt(10));
    const res = try expectArgsUnchanged(h, "zttp:sse", "sseEvents", &.{ try h.str("event: msg\ndata: hi\n\n"), bounds.toValue() }, &.{1});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
}

fn makeLogProbe(comptime export_name: []const u8) ImmutabilityProbeFn {
    return struct {
        fn run(h: *ImmutabilityHarness) !void {
            const fields = try h.buildCoerciveInput();
            const before = try h.snapshotValue(std.testing.allocator, fields);
            defer std.testing.allocator.free(before);
            const res = try h.callLogMuted(export_name, fields);
            try std.testing.expect(res.isUndefined());
            const after = try h.snapshotValue(std.testing.allocator, fields);
            defer std.testing.allocator.free(after);
            try std.testing.expectEqualStrings(before, after);
        }
    }.run;
}

fn probeDecodeQuery(h: *ImmutabilityHarness) !void {
    try h.registerCoerciveSchema("census_query");
    const input = try h.buildCoerciveInput();
    const res = try expectArgsUnchanged(h, "zttp:decode", "decodeQuery", &.{ try h.str("census_query"), input }, &.{1});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
    try std.testing.expectEqual(@as(i32, 42), (try h.getProp(ImmutabilityHarness.resultPayload(res), "page")).?.getInt());
}

fn probeValidateObject(h: *ImmutabilityHarness) !void {
    try h.registerCoerciveSchema("census_validate");
    const input = try h.buildAlreadyTypedInput();
    const res = try expectArgsUnchanged(h, "zttp:validate", "validateObject", &.{ try h.str("census_validate"), input }, &.{1});
    try std.testing.expect(ImmutabilityHarness.resultIsOk(res));
}

const immutability_census = [_]ImmutabilityCensusRow{
    // zttp:env
    .{ .specifier = "zttp:env", .name = "env", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:crypto
    .{ .specifier = "zttp:crypto", .name = "sha256", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:crypto", .name = "hmacSha256", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:crypto", .name = "base64Encode", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:crypto", .name = "base64Decode", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:router
    .{ .specifier = "zttp:router", .name = "routerMatch", .coverage = .{ .probe = probeRouterMatch } },

    // zttp:auth
    .{ .specifier = "zttp:auth", .name = "parseBearer", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:auth", .name = "jwtVerify", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:auth", .name = "jwtSign", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:auth", .name = "verifyWebhookSignature", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:auth", .name = "timingSafeEqual", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },

    // zttp:validate
    .{ .specifier = "zttp:validate", .name = "schemaCompile", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:validate", .name = "validateJson", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:validate", .name = "validateObject", .coverage = .{ .probe = probeValidateObject } },
    .{ .specifier = "zttp:validate", .name = "coerceJson", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:validate", .name = "schemaDrop", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:decode
    .{ .specifier = "zttp:decode", .name = "decodeJson", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:decode", .name = "decodeForm", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:decode", .name = "decodeQuery", .coverage = .{ .probe = probeDecodeQuery } },
    .{ .specifier = "zttp:decode", .name = "decodeFormMultipart", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },

    // zttp:cache
    .{ .specifier = "zttp:cache", .name = "cacheGet", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:cache", .name = "cacheSet", .coverage = .{ .no_mutable_container_arg = "string and number parameters only" } },
    .{ .specifier = "zttp:cache", .name = "cacheDelete", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:cache", .name = "cacheIncr", .coverage = .{ .no_mutable_container_arg = "string and number parameters only" } },
    .{ .specifier = "zttp:cache", .name = "cacheStats", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:collections
    .{ .specifier = "zttp:collections", .name = "dictEmpty", .coverage = .{ .no_mutable_container_arg = "takes zero parameters" } },
    .{ .specifier = "zttp:collections", .name = "dictFromEntries", .coverage = .{ .probe = probeDictFromEntries } },
    .{ .specifier = "zttp:collections", .name = "dictGet", .coverage = .{ .probe = probeDictGet } },
    .{ .specifier = "zttp:collections", .name = "dictSet", .coverage = .{ .probe = probeDictSet } },
    .{ .specifier = "zttp:collections", .name = "dictRemove", .coverage = .{ .probe = probeDictRemove } },
    .{ .specifier = "zttp:collections", .name = "dictHas", .coverage = .{ .probe = probeDictHas } },
    .{ .specifier = "zttp:collections", .name = "dictEntries", .coverage = .{ .probe = probeDictEntries } },
    .{ .specifier = "zttp:collections", .name = "dictMapValues", .coverage = .{ .probe = probeDictMapValues } },
    .{ .specifier = "zttp:collections", .name = "dictFilter", .coverage = .{ .probe = probeDictFilter } },
    .{ .specifier = "zttp:collections", .name = "dictFold", .coverage = .{ .probe = probeDictFold } },

    // zttp:bytes
    .{ .specifier = "zttp:bytes", .name = "bytesFromOctets", .coverage = .{ .probe = probeBytesFromOctets } },
    .{ .specifier = "zttp:bytes", .name = "bytesLength", .coverage = .{ .no_mutable_container_arg = "immutable Bytes parameter only" } },
    .{ .specifier = "zttp:bytes", .name = "byteAt", .coverage = .{ .no_mutable_container_arg = "immutable Bytes and number parameters only" } },
    .{ .specifier = "zttp:bytes", .name = "sliceBytes", .coverage = .{ .no_mutable_container_arg = "immutable Bytes and number parameters only" } },
    .{ .specifier = "zttp:bytes", .name = "concatBytes", .coverage = .{ .probe = probeConcatBytes } },
    .{ .specifier = "zttp:bytes", .name = "encodeUtf8", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:bytes", .name = "decodeUtf8", .coverage = .{ .no_mutable_container_arg = "immutable Bytes parameter only" } },
    .{ .specifier = "zttp:bytes", .name = "decodeBase64", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:bytes", .name = "encodeBase64", .coverage = .{ .no_mutable_container_arg = "immutable Bytes parameter only" } },

    // zttp:json
    .{ .specifier = "zttp:json", .name = "parseJson", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:json", .name = "parseJsonBytes", .coverage = .{ .no_mutable_container_arg = "immutable Bytes parameter only" } },
    .{ .specifier = "zttp:json", .name = "stringifyJson", .coverage = .{ .probe = probeStringifyJson } },

    // zttp:result
    .{ .specifier = "zttp:result", .name = "ok", .coverage = .{ .probe = probeResultOk } },
    .{ .specifier = "zttp:result", .name = "err", .coverage = .{ .probe = probeResultErr } },
    .{ .specifier = "zttp:result", .name = "mapResult", .coverage = .{ .probe = probeMapResult } },
    .{ .specifier = "zttp:result", .name = "mapError", .coverage = .{ .probe = probeMapError } },
    .{ .specifier = "zttp:result", .name = "andThen", .coverage = .{ .probe = probeAndThen } },
    .{ .specifier = "zttp:result", .name = "orElse", .coverage = .{ .probe = probeOrElse } },
    .{ .specifier = "zttp:result", .name = "unwrapOr", .coverage = .{ .probe = probeUnwrapOr } },
    .{ .specifier = "zttp:result", .name = "collectAll", .coverage = .{ .probe = probeCollectAll } },

    // zttp:sql
    .{ .specifier = "zttp:sql", .name = "sql", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:sql", .name = "sqlOne", .coverage = .{ .probe = probeSqlOne } },
    .{ .specifier = "zttp:sql", .name = "sqlMany", .coverage = .{ .probe = probeSqlMany } },
    .{ .specifier = "zttp:sql", .name = "sqlExec", .coverage = .{ .probe = probeSqlExec } },

    // zttp:url
    .{ .specifier = "zttp:url", .name = "urlParse", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:url", .name = "urlSearchParams", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:url", .name = "urlEncode", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:url", .name = "urlDecode", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:id
    .{ .specifier = "zttp:id", .name = "uuid", .coverage = .{ .no_mutable_container_arg = "takes zero parameters" } },
    .{ .specifier = "zttp:id", .name = "ulid", .coverage = .{ .no_mutable_container_arg = "takes zero parameters" } },
    .{ .specifier = "zttp:id", .name = "nanoid", .coverage = .{ .no_mutable_container_arg = "number parameter only" } },

    // zttp:http
    .{ .specifier = "zttp:http", .name = "parseCookies", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:http", .name = "setCookie", .coverage = .{ .probe = probeSetCookie } },
    .{ .specifier = "zttp:http", .name = "negotiate", .coverage = .{ .no_mutable_container_arg = "string parameters only" } },
    .{ .specifier = "zttp:http", .name = "parseContentType", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:http", .name = "cors", .coverage = .{ .probe = probeCors } },

    // zttp:log
    .{ .specifier = "zttp:log", .name = "logDebug", .coverage = .{ .probe = makeLogProbe("logDebug") } },
    .{ .specifier = "zttp:log", .name = "logInfo", .coverage = .{ .probe = makeLogProbe("logInfo") } },
    .{ .specifier = "zttp:log", .name = "logWarn", .coverage = .{ .probe = makeLogProbe("logWarn") } },
    .{ .specifier = "zttp:log", .name = "logError", .coverage = .{ .probe = makeLogProbe("logError") } },

    // zttp:text
    .{ .specifier = "zttp:text", .name = "escapeHtml", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:text", .name = "unescapeHtml", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:text", .name = "slugify", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:text", .name = "truncate", .coverage = .{ .no_mutable_container_arg = "string and number parameters only" } },
    .{ .specifier = "zttp:text", .name = "mask", .coverage = .{ .no_mutable_container_arg = "string and number parameters only" } },

    // zttp:time
    .{ .specifier = "zttp:time", .name = "formatIso", .coverage = .{ .no_mutable_container_arg = "number parameter only" } },
    .{ .specifier = "zttp:time", .name = "formatHttp", .coverage = .{ .no_mutable_container_arg = "number parameter only" } },
    .{ .specifier = "zttp:time", .name = "parseIso", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },
    .{ .specifier = "zttp:time", .name = "addSeconds", .coverage = .{ .no_mutable_container_arg = "number parameters only" } },

    // zttp:ratelimit
    .{ .specifier = "zttp:ratelimit", .name = "rateCheck", .coverage = .{ .no_mutable_container_arg = "string and number parameters only" } },
    .{ .specifier = "zttp:ratelimit", .name = "rateReset", .coverage = .{ .no_mutable_container_arg = "string parameter only" } },

    // zttp:fetch
    .{ .specifier = "zttp:fetch", .name = "fetch", .coverage = .{ .probe = probeFetch } },
    .{ .specifier = "zttp:fetch", .name = "fetchWithRetry", .coverage = .{ .probe = probeFetchWithRetry } },

    // zttp:sse
    .{ .specifier = "zttp:sse", .name = "sseEvents", .coverage = .{ .probe = probeSseEvents } },
};

fn findImmutabilityCensusRow(specifier: []const u8, name: []const u8) ?ImmutabilityCensusRow {
    for (immutability_census) |row| {
        if (std.mem.eql(u8, row.specifier, specifier) and std.mem.eql(u8, row.name, name)) return row;
    }
    return null;
}

test "census: every builtin export is non-mutating on aliased JS object and array arguments" {
    // Bijection check: no duplicate or stale rows in the census table.
    for (immutability_census, 0..) |row, i| {
        if (findExport(row.specifier, row.name) == null) {
            std.debug.print("immutability census: stale row {s}#{s}\n", .{ row.specifier, row.name });
            return error.StaleImmutabilityCensusRow;
        }
        for (immutability_census[i + 1 ..]) |other| {
            if (std.mem.eql(u8, row.specifier, other.specifier) and std.mem.eql(u8, row.name, other.name)) {
                std.debug.print("immutability census: duplicate row {s}#{s}\n", .{ row.specifier, row.name });
                return error.DuplicateImmutabilityCensusRow;
            }
        }
    }

    var total_exports: usize = 0;
    var probed_count: usize = 0;
    var non_container_count: usize = 0;

    for (&all) |*binding| {
        for (binding.exports) |func| {
            total_exports += 1;
            const row = findImmutabilityCensusRow(binding.specifier, func.name) orelse {
                std.debug.print("immutability census: missing export {s}#{s}\n", .{ binding.specifier, func.name });
                return error.MissingImmutabilityCensusRow;
            };
            switch (row.coverage) {
                .probe => |probe_fn| {
                    const h = try ImmutabilityHarness.create();
                    defer h.destroy();
                    try probe_fn(h);
                    probed_count += 1;
                },
                .no_mutable_container_arg => |reason| {
                    try std.testing.expect(reason.len > 0);
                    for (func.param_types) |pt| {
                        if (paramKindAcceptsMutableContainer(pt)) {
                            std.debug.print(
                                "immutability census: {s}#{s} accepts mutable container param `{s}` and requires a behavioral probe\n",
                                .{ binding.specifier, func.name, @tagName(pt) },
                            );
                            return error.ContainerParamRequiresProbe;
                        }
                    }
                    non_container_count += 1;
                },
            }
        }
    }

    // Exact count check (serves as non-vacuity floor and pins the census against silent drops).
    try std.testing.expectEqual(@as(usize, 89), total_exports);
    try std.testing.expectEqual(@as(usize, 35), probed_count);
    try std.testing.expectEqual(@as(usize, 54), non_container_count);
    try std.testing.expectEqual(immutability_census.len, total_exports);
}
