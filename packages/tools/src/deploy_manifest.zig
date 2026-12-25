//! Proven Deployment Facts
//!
//! Extracts platform-agnostic proven deployment facts from compiler-proven
//! handler contracts. The contract captures exactly what a handler does (env
//! vars, egress hosts, cache namespaces, routes) as proven facts - not
//! heuristic guesses.
//!
//! `proofs/review`, `live_reload`, and `build_command` consume
//! `extractProvenFacts`, the fact types, and `default_cost_body_limit`.

const std = @import("std");
const zts = @import("zts");
const handler_contract = zts.handler_contract;
const HandlerContract = zts.HandlerContract;

// -------------------------------------------------------------------------
// Platform-agnostic proven facts
// -------------------------------------------------------------------------

pub const ProofLevel = zts.ContractProof.Level;
pub const default_cost_body_limit: u64 = 1024 * 1024;

pub const ProvenRoute = struct {
    pattern: []const u8,
    is_prefix: bool,
};

pub const ProvenFacts = struct {
    env_vars: []const []const u8,
    env_proven: bool,

    egress_endpoints: []const []const u8,
    egress_proven: bool,

    cache_namespaces: []const []const u8,
    cache_proven: bool,

    routes: []const ProvenRoute,

    proof_level: ProofLevel,

    retry_safe: bool = false,
    read_only: bool = false,
    injection_safe: bool = false,
    idempotent: bool = false,
    state_isolated: bool = false,
    /// True when the handler has no `Date.now()` or `Math.random()` call
    /// sites. Surfaced in the live HUD so authors see `+deterministic`
    /// flip when they introduce a non-deterministic builtin.
    deterministic: bool = false,

    // Data flow provenance
    no_secret_leakage: bool = false,
    no_credential_leakage: bool = false,
    input_validated: bool = false,
    pii_contained: bool = false,

    // Verification
    results_safe: bool = false,

    // Fault coverage
    fault_covered: bool = false,

    // Caller check
    authenticated: bool = false,
};

// -------------------------------------------------------------------------
// Fact extraction
// -------------------------------------------------------------------------

/// Derive platform-agnostic ProvenFacts from a HandlerContract.
/// All slices in the returned struct point into the contract's owned data
/// The caller must keep the contract alive while using the facts.
pub fn extractProvenFacts(
    allocator: std.mem.Allocator,
    contract: *const HandlerContract,
) !struct { facts: ProvenFacts, routes_buf: []ProvenRoute } {
    // Build routes from contract
    var routes: std.ArrayList(ProvenRoute) = .empty;
    errdefer routes.deinit(allocator);

    for (contract.routes.items) |route| {
        try routes.append(allocator, .{
            .pattern = route.pattern,
            .is_prefix = std.mem.eql(u8, route.route_type, "prefix"),
        });
    }

    const routes_buf = try routes.toOwnedSlice(allocator);

    const proof_level = deriveProofLevel(contract);

    return .{
        .facts = .{
            .env_vars = contract.env.literal.items,
            .env_proven = !contract.env.dynamic,
            .egress_endpoints = contract.egress.endpoints.items,
            .egress_proven = !contract.egress.dynamic,
            .cache_namespaces = contract.cache.namespaces.items,
            .cache_proven = !contract.cache.dynamic,
            .routes = routes_buf,
            .proof_level = proof_level,
            .retry_safe = if (contract.properties) |p| p.retry_safe else false,
            .read_only = if (contract.properties) |p| p.read_only else false,
            .injection_safe = if (contract.properties) |p| p.injection_safe else false,
            .idempotent = if (contract.properties) |p| p.idempotent else false,
            .state_isolated = if (contract.properties) |p| p.state_isolated else false,
            .deterministic = if (contract.properties) |p| p.deterministic else false,
            .no_secret_leakage = if (contract.properties) |p| p.no_secret_leakage else false,
            .no_credential_leakage = if (contract.properties) |p| p.no_credential_leakage else false,
            .input_validated = if (contract.properties) |p| p.input_validated else false,
            .pii_contained = if (contract.properties) |p| p.pii_contained else false,
            .results_safe = if (contract.verification) |v| v.results_safe else false,
            .fault_covered = if (contract.properties) |p| p.fault_covered else false,
            .authenticated = if (contract.properties) |p| p.authenticated else false,
        },
        .routes_buf = routes_buf,
    };
}

pub const deriveProofLevel = zts.ContractProof.level;

// -------------------------------------------------------------------------
// Tests
// -------------------------------------------------------------------------

fn makeTestContract(allocator: std.mem.Allocator) !HandlerContract {
    const path = try allocator.dupe(u8, "handler.ts");
    return handler_contract.emptyContract(path);
}

test "deriveProofLevel none when no verification" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    try std.testing.expectEqual(ProofLevel.none, deriveProofLevel(&contract));
}

test "deriveProofLevel complete when all checks pass and no dynamic" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = true,
        .unreachable_code = false,
        .bytecode_verified = true,
    };

    try std.testing.expectEqual(ProofLevel.complete, deriveProofLevel(&contract));
}

test "deriveProofLevel partial when dynamic env" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = true,
        .unreachable_code = false,
        .bytecode_verified = true,
    };
    contract.env.dynamic = true;

    try std.testing.expectEqual(ProofLevel.partial, deriveProofLevel(&contract));
}

test "deriveProofLevel partial when check fails" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = false,
        .unreachable_code = false,
        .bytecode_verified = true,
    };

    try std.testing.expectEqual(ProofLevel.partial, deriveProofLevel(&contract));
}

test "extractProvenFacts minimal contract" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    const result = try extractProvenFacts(allocator, &contract);
    defer allocator.free(result.routes_buf);

    const facts = result.facts;
    try std.testing.expectEqual(@as(usize, 0), facts.env_vars.len);
    try std.testing.expect(facts.env_proven);
    try std.testing.expectEqual(@as(usize, 0), facts.routes.len);
    try std.testing.expectEqual(ProofLevel.none, facts.proof_level);
}

test "extractProvenFacts with env and egress" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);

    const env1 = try allocator.dupe(u8, "JWT_SECRET");
    try contract.env.literal.append(allocator, env1);
    const env2 = try allocator.dupe(u8, "API_KEY");
    try contract.env.literal.append(allocator, env2);

    const host1 = try allocator.dupe(u8, "api.stripe.com");
    try contract.egress.endpoints.append(allocator, host1);
    contract.egress.dynamic = true;

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = true,
        .unreachable_code = false,
        .bytecode_verified = true,
    };

    const result = try extractProvenFacts(allocator, &contract);
    defer allocator.free(result.routes_buf);

    const facts = result.facts;
    try std.testing.expectEqual(@as(usize, 2), facts.env_vars.len);
    try std.testing.expectEqualStrings("JWT_SECRET", facts.env_vars[0]);
    try std.testing.expectEqualStrings("API_KEY", facts.env_vars[1]);
    try std.testing.expect(facts.env_proven);
    try std.testing.expectEqual(@as(usize, 1), facts.egress_endpoints.len);
    try std.testing.expect(!facts.egress_proven);
    try std.testing.expectEqual(ProofLevel.partial, facts.proof_level);
}

/// The seven properties whose absence must read as false. A contract with
/// `properties == null` proved none of them.
const security_property_names = [_][]const u8{
    "injection_safe",
    "state_isolated",
    "deterministic",
    "no_secret_leakage",
    "no_credential_leakage",
    "input_validated",
    "pii_contained",
};

test "extractProvenFacts reads every security property as false when properties is null" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);
    try std.testing.expect(contract.properties == null);

    const result = try extractProvenFacts(allocator, &contract);
    defer allocator.free(result.routes_buf);

    inline for (security_property_names) |name| {
        try std.testing.expect(!@field(result.facts, name));
    }
}

test "extractProvenFacts keeps a proven property when properties is set" {
    const allocator = std.testing.allocator;
    var contract = try makeTestContract(allocator);
    defer contract.deinit(allocator);
    contract.properties = .{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = false,
        .deterministic = true,
        .has_egress = false,
        .injection_safe = true,
    };

    const result = try extractProvenFacts(allocator, &contract);
    defer allocator.free(result.routes_buf);

    try std.testing.expect(result.facts.injection_safe);
    try std.testing.expect(result.facts.deterministic);
}

// A property that nothing proved reads as not held. No `bool` field of
// `ProvenFacts` may default to true, so a new property added with `= true`
// fails the build instead of reading as proven. A field with no default is
// allowed: the producer must then state it.
comptime {
    const info = @typeInfo(ProvenFacts).@"struct";
    for (info.field_names, info.field_attrs) |field, attrs| {
        if (@FieldType(ProvenFacts, field) == bool) {
            if (attrs.defaultValue(bool)) |default| {
                if (default) @compileError("ProvenFacts." ++ field ++ " must default to false");
            }
        }
    }
}

// -------------------------------------------------------------------------
// Projection census: HandlerProperties -> ProvenFacts
// -------------------------------------------------------------------------

const projection = zts.field_projection;

const not_carried = "ProvenFacts has no field for it, so neither the review card nor the proof ledger shows it";

/// The `HandlerProperties` fields that `ProvenFacts` does not copy by name.
const facts_source_exclusions = [_]projection.Exclusion{
    .{ .name = "pure", .reason = not_carried },
    .{ .name = "stateless", .reason = not_carried },
    .{ .name = "has_egress", .reason = "an inverse fact that the monotonic ratchets leave out on purpose; egress_endpoints and egress_proven carry the egress surface" },
    .{ .name = "result_safe", .reason = "ProvenFacts.results_safe reads contract.verification.results_safe instead" },
    .{ .name = "optional_safe", .reason = not_carried },
    .{ .name = "post_only", .reason = not_carried },
    .{ .name = "canonical", .reason = not_carried },
    .{ .name = "cost_bounded", .reason = not_carried },
    .{ .name = "max_io_depth", .reason = not_carried },
};

/// The `ProvenFacts` fields that do not come from `HandlerProperties`, each with its source.
const facts_target_exclusions = [_]projection.Exclusion{
    .{ .name = "env_vars", .reason = "contract.env.literal" },
    .{ .name = "env_proven", .reason = "not contract.env.dynamic" },
    .{ .name = "egress_endpoints", .reason = "contract.egress.endpoints" },
    .{ .name = "egress_proven", .reason = "not contract.egress.dynamic" },
    .{ .name = "cache_namespaces", .reason = "contract.cache.namespaces" },
    .{ .name = "cache_proven", .reason = "not contract.cache.dynamic" },
    .{ .name = "routes", .reason = "contract.routes" },
    .{ .name = "proof_level", .reason = "deriveProofLevel over the contract verification and dynamic flags" },
    .{ .name = "results_safe", .reason = "contract.verification.results_safe, not HandlerProperties.result_safe" },
};

comptime {
    projection.requireCoverage(zts.HandlerProperties, ProvenFacts, &facts_source_exclusions, &facts_target_exclusions);
}

test "extractProvenFacts copies every HandlerProperties field that ProvenFacts carries" {
    const allocator = std.testing.allocator;
    // Run once with every flag true and once with every flag false, so a field
    // that the projection forgets reads as a default in at least one run.
    const flag_values = [_]bool{ true, false };
    inline for (flag_values) |flag| {
        var contract = try makeTestContract(allocator);
        defer contract.deinit(allocator);
        var source = std.mem.zeroes(zts.HandlerProperties);
        inline for (@typeInfo(zts.HandlerProperties).@"struct".field_names) |field| {
            if (@FieldType(zts.HandlerProperties, field) == bool) @field(source, field) = flag;
        }
        contract.properties = source;

        const result = try extractProvenFacts(allocator, &contract);
        defer allocator.free(result.routes_buf);

        var compared: usize = 0;
        inline for (@typeInfo(zts.HandlerProperties).@"struct".field_names) |field| {
            if (comptime !projection.isExcluded(&facts_source_exclusions, field)) {
                try std.testing.expectEqual(@field(source, field), @field(result.facts, field));
                compared += 1;
            }
        }
        // The floor: twelve of the 21 fields are carried.
        try std.testing.expectEqual(@as(usize, 12), compared);
    }
}

test "extractProvenFacts reads results_safe from verification and not from result_safe" {
    const allocator = std.testing.allocator;
    const flag_values = [_]bool{ true, false };
    inline for (flag_values) |flag| {
        var contract = try makeTestContract(allocator);
        defer contract.deinit(allocator);
        var source = std.mem.zeroes(zts.HandlerProperties);
        // The property bit takes the opposite value, so a copy from it would show.
        source.result_safe = !flag;
        contract.properties = source;
        contract.verification = .{
            .exhaustive_returns = false,
            .results_safe = flag,
            .unreachable_code = false,
            .bytecode_verified = false,
        };

        const result = try extractProvenFacts(allocator, &contract);
        defer allocator.free(result.routes_buf);
        try std.testing.expectEqual(flag, result.facts.results_safe);
    }
}
