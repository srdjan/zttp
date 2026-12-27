//! JSON serializer for `HandlerContract`. Wire-format owner — any change here
//! must round-trip through `parseFromJson` (contract_json_parser.zig). Extracted
//! from handler_contract.zig as the first step of splitting that 7k-line file
//! along its natural seams.

const std = @import("std");
const json_utils = @import("zts-base").json_utils;
const contract_types = @import("contract_types.zig");
const contract_json_parser = @import("contract_json_parser.zig");

const HandlerContract = contract_types.HandlerContract;
const ApiParamInfo = contract_types.ApiParamInfo;
const ApiBodyInfo = contract_types.ApiBodyInfo;
const ApiResponseInfo = contract_types.ApiResponseInfo;
const CapabilityMatrix = contract_types.CapabilityMatrix;

const writeJsonString = json_utils.writeJsonString;

const JsonVersion = enum { v1, v2 };

fn WriterError(comptime Writer: type) type {
    return switch (@typeInfo(Writer)) {
        .pointer => |ptr| ptr.child.Error,
        else => Writer.Error,
    };
}

/// Write the contract as JSON to a writer.
/// Keeps `error.OutOfMemory` in the returned error set for source compatibility
/// with callers that switch exhaustively on serializer errors.
pub fn writeContractJson(
    contract: *const HandlerContract,
    writer: anytype,
) (WriterError(@TypeOf(writer)) || error{OutOfMemory})!void {
    return writeContractJsonVersion(.v1, contract, writer);
}

/// Version 2: the same contract, snake_case keys, for the version-2 agent wire.
pub fn writeContractJsonV2(
    contract: *const HandlerContract,
    writer: anytype,
) (WriterError(@TypeOf(writer)) || error{OutOfMemory})!void {
    return writeContractJsonVersion(.v2, contract, writer);
}

fn writeContractJsonVersion(
    comptime json_version: JsonVersion,
    contract: *const HandlerContract,
    writer: anytype,
) !void {
    try writer.writeAll("{\n");

    // version
    try writer.print("  \"version\": {d},\n", .{if (json_version == .v1) contract.version else 2});

    try writeHandlerJson(writer, &contract.handler);
    try writeSourceIdentityJson(json_version, writer, &contract.source_identity);
    try writeRoutesJson(json_version, writer, contract);

    // modules
    try writer.writeAll("  \"modules\": ");
    try writeStringList(writer, contract.modules.items);
    try writer.writeAll(",\n");

    try writeSandboxJson(json_version, writer, contract);
    try writeFunctionsJson(writer, contract);
    try writeEnvJson(writer, &contract.env);
    try writeEgressJson(writer, &contract.egress);
    try writeCacheJson(writer, &contract.cache);
    try writeSqlJson(writer, &contract.sql);
    try writeApiJson(json_version, writer, &contract.api);
    try writeVerificationJson(json_version, writer, contract.verification);
    try writeFaultCoverageJson(json_version, writer, contract.fault_coverage);
    try writeRateLimitingJson(json_version, writer, contract.rate_limiting);
    try writePropertiesJson(json_version, writer, contract.properties);
    try writeIntentJson(json_version, writer, contract);
    try writeBehaviorsJson(json_version, writer, contract);

    // declaredSpecs: effective active spec names. Source `Proof<T, P>`
    // narrows this set; without one it contains each v1 spec that is not opt-in.
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "declaredSpecs") ++ "\": ");
    try writeStringList(writer, contract.declared_specs.items);
    try writer.writeAll(",\n");

    try writeSpecDiagnosticsJson(json_version, writer, contract);

    // costEnvelope (optional)
    if (contract.cost_envelope) |*envelope| {
        try writeCostEnvelopeJson(json_version, writer, envelope);
    } else {
        try writer.writeAll("  \"" ++ comptime contractKey(json_version, "costEnvelope") ++ "\": null,\n");
    }

    try writeExtensionsJson(json_version, writer, contract);
    try writePartnerContractSections(json_version, writer, contract);

    try writer.writeAll("\n}\n");
}

/// `items` as a JSON array of strings on one line.
fn writeStringList(writer: anytype, items: []const []const u8) !void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeJsonString(writer, item);
    }
    try writer.writeByte(']');
}

/// A boolean between the text before it and the text after it.
fn writeBoolField(writer: anytype, head: []const u8, value: bool, tail: []const u8) !void {
    try writer.writeAll(head);
    try writer.writeAll(if (value) "true" else "false");
    try writer.writeAll(tail);
}

fn writeHandlerJson(writer: anytype, handler: *const contract_types.HandlerLoc) !void {
    try writer.writeAll("  \"handler\": {\n");
    try writer.writeAll("    \"path\": ");
    try writeJsonString(writer, handler.path);
    try writer.writeAll(",\n");
    try writer.print("    \"line\": {d},\n", .{handler.line});
    try writer.print("    \"column\": {d}\n", .{handler.column});
    try writer.writeAll("  },\n");
}

/// Source-profile identity binds the core grammar and executable semantics.
fn writeSourceIdentityJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    identity: *const contract_types.SourceIdentity,
) !void {
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "sourceIdentity") ++ "\": {\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "coreProfileId") ++ "\": ");
    try writeJsonString(writer, identity.core_profile.id());
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "coreGrammarHash") ++ "\": ");
    try json_utils.writeJsonHex(writer, identity.core_grammar_hash);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "semanticsHash") ++ "\": ");
    try json_utils.writeJsonHex(writer, identity.semantics_hash);
    try writer.writeAll("\n  },\n");
}

fn writeRoutesJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    try writer.writeAll("  \"routes\": [");
    for (contract.routes.items, 0..) |route, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    {\n");
        try writer.writeAll("      \"pattern\": ");
        try writeJsonString(writer, route.pattern);
        try writer.writeAll(",\n");
        try writer.writeAll("      \"type\": ");
        try writeJsonString(writer, route.route_type);
        try writer.writeAll(",\n");
        try writer.writeAll("      \"field\": ");
        try writeJsonString(writer, route.field);
        try writer.writeAll(",\n");
        try writer.print("      \"status\": {d},\n", .{route.status});
        try writer.writeAll("      \"" ++ comptime contractKey(json_version, "contentType") ++ "\": ");
        try writeJsonString(writer, route.content_type);
        try writer.writeAll("\n    }");
    }
    if (contract.routes.items.len > 0) {
        try writer.writeAll("\n  ");
    }
    try writer.writeAll("],\n");
}

fn writeSandboxJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    try writer.writeAll("  \"sandbox\": {\n");
    // Every producer sets `capabilities` before writing, so the null case here
    // only arises for a contract parsed from a pre-sandbox document and then
    // re-serialized. Write an empty matrix for it rather than omitting the
    // keys: the sandbox block's other fields must still be written, and a
    // sandbox block without a `capabilities` key is a shape no reader has ever
    // had to handle.
    const caps = contract.capabilities orelse CapabilityMatrix.empty;
    try writer.writeAll("    \"capabilities\": [");
    for (caps.slice(), 0..) |cap, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeJsonString(writer, @tagName(cap));
    }
    try writer.writeAll("],\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "capabilityHash") ++ "\": ");
    try json_utils.writeJsonHex(writer, caps.hash);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "declaredBudget") ++ "\": [");
    for (contract.capability_budget.slice(), 0..) |cap, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeJsonString(writer, @tagName(cap));
    }
    try writer.writeAll("],\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "policyHash") ++ "\": ");
    try json_utils.writeJsonHex(writer, contract.policy_hash);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "wasmPolicyHash") ++ "\": ");
    try json_utils.writeJsonHex(writer, contract.wasm_policy_hash);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "artifactSha256") ++ "\": ");
    try json_utils.writeJsonHex(writer, contract.artifact_sha256);
    try writer.writeAll("\n");
    try writer.writeAll("  },\n");
}

fn writeFunctionsJson(writer: anytype, contract: *const HandlerContract) !void {
    try writer.writeAll("  \"functions\": {");
    for (contract.functions.items, 0..) |entry, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    ");
        try writeJsonString(writer, entry.module);
        try writer.writeAll(": ");
        try writeStringList(writer, entry.names.items);
    }
    if (contract.functions.items.len > 0) {
        try writer.writeAll("\n  ");
    }
    try writer.writeAll("},\n");
}

fn writeEnvJson(writer: anytype, env: *const contract_types.EnvInfo) !void {
    try writer.writeAll("  \"env\": {\n");
    try writer.writeAll("    \"literal\": ");
    try writeStringList(writer, env.literal.items);
    try writer.writeAll(",\n");
    const has_public = env.public.items.len > 0;
    try writeBoolField(writer, "    \"dynamic\": ", env.dynamic, if (has_public) ",\n" else "\n");
    if (has_public) {
        try writer.writeAll("    \"public\": ");
        try writeStringList(writer, env.public.items);
        try writer.writeAll("\n");
    }
    try writer.writeAll("  },\n");
}

fn writeEgressJson(writer: anytype, egress: *const contract_types.EgressInfo) !void {
    try writer.writeAll("  \"egress\": {\n");
    try writer.writeAll("    \"endpoints\": ");
    try writeStringList(writer, egress.endpoints.items);
    try writer.writeAll(",\n");
    if (egress.urls.items.len > 0) {
        try writer.writeAll("    \"urls\": ");
        try writeStringList(writer, egress.urls.items);
        try writer.writeAll(",\n");
    }
    try writeBoolField(writer, "    \"dynamic\": ", egress.dynamic, "\n");
    try writer.writeAll("  },\n");
}

fn writeCacheJson(writer: anytype, cache: *const contract_types.CacheInfo) !void {
    try writer.writeAll("  \"cache\": {\n");
    try writer.writeAll("    \"namespaces\": ");
    try writeStringList(writer, cache.namespaces.items);
    try writer.writeAll(",\n");
    try writeBoolField(writer, "    \"dynamic\": ", cache.dynamic, "\n");
    try writer.writeAll("  },\n");
}

fn writeSqlJson(writer: anytype, sql: *const contract_types.SqlInfo) !void {
    try writer.writeAll("  \"sql\": {\n");
    try writer.writeAll("    \"backend\": \"sqlite\",\n");
    try writer.writeAll("    \"queries\": [");
    for (sql.queries.items, 0..) |query, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n      {\n");
        try writer.writeAll("        \"name\": ");
        try writeJsonString(writer, query.name);
        try writer.writeAll(",\n");
        // Persist the statement text: it is the identity discriminator that lets
        // `prove` classify a same-name query whose body changed as breaking.
        try writer.writeAll("        \"statement\": ");
        try writeJsonString(writer, query.statement);
        try writer.writeAll(",\n");
        try writer.writeAll("        \"operation\": ");
        try writeJsonString(writer, query.operation);
        try writer.writeAll(",\n");
        try writer.writeAll("        \"tables\": ");
        try writeStringList(writer, query.tables.items);
        try writer.writeAll("\n");
        try writer.writeAll("      }");
    }
    if (sql.queries.items.len > 0) {
        try writer.writeAll("\n    ");
    }
    try writer.writeAll("],\n");
    try writeBoolField(writer, "    \"dynamic\": ", sql.dynamic, "\n");
    try writer.writeAll("  },\n");
}

fn writeApiJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    api: *const contract_types.ApiInfo,
) !void {
    try writer.writeAll("  \"api\": {\n");

    try writer.writeAll("    \"schemas\": [");
    for (api.schemas.items, 0..) |schema, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n      {\n");
        try writer.writeAll("        \"name\": ");
        try writeJsonString(writer, schema.name);
        try writer.writeAll(",\n");
        try writer.writeAll("        \"schema\": ");
        try writer.writeAll(schema.schema_json);
        try writer.writeAll("\n      }");
    }
    if (api.schemas.items.len > 0) {
        try writer.writeAll("\n    ");
    }
    try writer.writeAll("],\n");

    try writer.writeAll("    \"requests\": {\n");
    try writer.writeAll("      \"" ++ comptime contractKey(json_version, "schemaRefs") ++ "\": ");
    try writeStringList(writer, api.requests.schema_refs.items);
    try writer.writeAll(",\n");
    try writeBoolField(writer, "      \"dynamic\": ", api.requests.dynamic, "\n");
    try writer.writeAll("    },\n");

    try writer.writeAll("    \"auth\": {\n");
    try writeBoolField(writer, "      \"bearer\": ", api.auth.bearer, ",\n");
    try writeBoolField(writer, "      \"jwt\": ", api.auth.jwt, "\n");
    try writer.writeAll("    },\n");

    try writer.writeAll("    \"routes\": [");
    for (api.routes.items, 0..) |*route, i| {
        if (i > 0) try writer.writeAll(",");
        try writeApiRouteJson(json_version, writer, route);
    }
    if (api.routes.items.len > 0) {
        try writer.writeAll("\n    ");
    }
    try writer.writeAll("],\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "schemasDynamic") ++ "\": ", api.schemas_dynamic, ",\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "routesDynamic") ++ "\": ", api.routes_dynamic, "\n");
    try writer.writeAll("  },\n");
}

fn writeApiRouteJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    route: *const contract_types.ApiRouteInfo,
) !void {
    try writer.writeAll("\n      {\n");
    try writer.writeAll("        \"method\": ");
    try writeJsonString(writer, route.method);
    try writer.writeAll(",\n");
    try writer.writeAll("        \"path\": ");
    try writeJsonString(writer, route.path);
    try writer.writeAll(",\n");
    try writer.writeAll("        \"" ++ comptime contractKey(json_version, "requestSchemaRefs") ++ "\": ");
    try writeStringList(writer, route.request_schema_refs.items);
    try writer.writeAll(",\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "requestSchemaDynamic") ++ "\": ", route.request_schema_dynamic, ",\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "requiresBearer") ++ "\": ", route.requires_bearer, ",\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "requiresJwt") ++ "\": ", route.requires_jwt, ",\n");
    try writer.writeAll("        \"" ++ comptime contractKey(json_version, "pathParams") ++ "\": [");
    for (route.path_params.items, 0..) |param, j| {
        if (j > 0) try writer.writeAll(",");
        try writeApiParamJson(writer, &param);
    }
    if (route.path_params.items.len > 0) {
        try writer.writeAll("\n        ");
    }
    try writer.writeAll("],\n");
    try writer.writeAll("        \"" ++ comptime contractKey(json_version, "queryParams") ++ "\": [");
    for (route.query_params.items, 0..) |param, j| {
        if (j > 0) try writer.writeAll(",");
        try writeApiParamJson(writer, &param);
    }
    if (route.query_params.items.len > 0) {
        try writer.writeAll("\n        ");
    }
    try writer.writeAll("],\n");
    try writer.writeAll("        \"" ++ comptime contractKey(json_version, "headerParams") ++ "\": [");
    for (route.header_params.items, 0..) |param, j| {
        if (j > 0) try writer.writeAll(",");
        try writeApiParamJson(writer, &param);
    }
    if (route.header_params.items.len > 0) {
        try writer.writeAll("\n        ");
    }
    try writer.writeAll("],\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "queryParamsDynamic") ++ "\": ", route.query_params_dynamic, ",\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "headerParamsDynamic") ++ "\": ", route.header_params_dynamic, ",\n");
    try writer.writeAll("        \"" ++ comptime contractKey(json_version, "requestBodies") ++ "\": [");
    for (route.request_bodies.items, 0..) |body, j| {
        if (j > 0) try writer.writeAll(",");
        try writeApiBodyJson(json_version, writer, &body);
    }
    if (route.request_bodies.items.len > 0) {
        try writer.writeAll("\n        ");
    }
    try writer.writeAll("],\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "requestBodiesDynamic") ++ "\": ", route.request_bodies_dynamic, ",\n");
    try writer.writeAll("        \"responses\": [");
    for (route.responses.items, 0..) |response, j| {
        if (j > 0) try writer.writeAll(",");
        try writeApiResponseJson(json_version, writer, &response);
    }
    if (route.responses.items.len > 0) {
        try writer.writeAll("\n        ");
    }
    try writer.writeAll("],\n");
    try writeBoolField(writer, "        \"" ++ comptime contractKey(json_version, "responsesDynamic") ++ "\": ", route.responses_dynamic, "\n");
    try writer.writeAll("      }");
}

/// Optional: `null` when the contract carries no verification record.
fn writeVerificationJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    verification: ?contract_types.VerificationInfo,
) !void {
    const v = verification orelse return writer.writeAll("  \"verification\": null,\n");
    try writer.writeAll("  \"verification\": {\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "exhaustiveReturns") ++ "\": ", v.exhaustive_returns, ",\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "resultsSafe") ++ "\": ", v.results_safe, ",\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "unreachableCode") ++ "\": ", v.unreachable_code, ",\n");
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "bytecodeVerified") ++ "\": ", v.bytecode_verified, "\n");
    try writer.writeAll("  },\n");
}

fn writeFaultCoverageJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    fault_coverage: ?contract_types.FaultCoverageInfo,
) !void {
    const fc = fault_coverage orelse
        return writer.writeAll("  \"" ++ comptime contractKey(json_version, "faultCoverage") ++ "\": null,\n");
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "faultCoverage") ++ "\": {\n");
    try writer.print("    \"" ++ comptime contractKey(json_version, "totalFailable") ++ "\": {d},\n", .{fc.total_failable});
    try writer.print("    \"covered\": {d},\n", .{fc.covered});
    try writer.print("    \"warnings\": {d},\n", .{fc.warnings});
    try writeBoolField(writer, "    \"" ++ comptime contractKey(json_version, "isCovered") ++ "\": ", fc.isCovered(), "\n");
    try writer.writeAll("  },\n");
}

fn writeRateLimitingJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    rate_limiting: ?contract_types.RateLimitInfo,
) !void {
    const rl = rate_limiting orelse
        return writer.writeAll("  \"" ++ comptime contractKey(json_version, "rateLimiting") ++ "\": null,\n");
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "rateLimiting") ++ "\": {\n");
    try writer.writeAll("    \"namespace\": ");
    try writeJsonString(writer, rl.namespace);
    try writeBoolField(writer, ",\n    \"dynamic\": ", rl.dynamic, "\n");
    try writer.writeAll("  },\n");
}

/// The `properties` object and its `provenSpecs` list. Without properties the
/// object is `null` and the list is empty.
fn writePropertiesJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    properties: ?contract_types.HandlerProperties,
) !void {
    const p = properties orelse {
        try writer.writeAll("  \"properties\": null,\n");
        try writer.writeAll("  \"" ++ comptime contractKey(json_version, "provenSpecs") ++ "\": [],\n");
        return;
    };
    try writer.writeAll("  \"properties\": {\n");
    try writeBooleanProperties(json_version, p, writer);
    if (p.max_io_depth) |depth| {
        try writer.print("    \"" ++ comptime contractKey(json_version, "maxIoDepth") ++ "\": {d}\n", .{depth});
    } else {
        try writer.writeAll("    \"" ++ comptime contractKey(json_version, "maxIoDepth") ++ "\": null\n");
    }
    try writer.writeAll("  },\n");

    // proven_specs: canonical, ordered list of property names the
    // compiler currently proves true. This is the field cross-build
    // ratchet checks diff against; the unsorted properties object above
    // stays for consumers that read the object form.
    var spec_buf: [contract_types.HandlerProperties.max_proven_specs]?[]const u8 = undefined;
    const proven_count = p.provenSpecNames(&spec_buf);
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "provenSpecs") ++ "\": [");
    for (spec_buf[0..proven_count], 0..) |name_opt, i| {
        if (name_opt) |nm| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("\"{s}\"", .{nm});
        }
    }
    try writer.writeAll("],\n");
}

/// Author-declared assertions outside the proof boundary. Optional.
fn writeIntentJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    const intent = contract.intent orelse return writer.writeAll("  \"intent\": null,\n");
    try writer.writeAll("  \"intent\": {\n");
    try writeBoolField(writer, "    \"dynamic\": ", intent.dynamic, ",\n");
    try writer.writeAll("    \"assertions\": [");
    for (intent.assertions.items, 0..) |assertion, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll("\n      {");
        try writer.writeAll("\n        \"name\": ");
        try writeJsonString(writer, assertion.name);
        try writer.writeAll(",\n        \"method\": ");
        try writeJsonString(writer, assertion.method);
        try writer.writeAll(",\n        \"path\": ");
        try writeJsonString(writer, assertion.path);
        try writer.writeAll(",\n        \"" ++ comptime contractKey(json_version, "requestBodyJson") ++ "\": ");
        if (assertion.request_body_json) |b| {
            try writeJsonString(writer, b);
        } else try writer.writeAll("null");
        try writer.writeAll(",\n        \"" ++ comptime contractKey(json_version, "expectedStatus") ++ "\": ");
        if (assertion.expected_status) |s| {
            try writer.print("{d}", .{s});
        } else try writer.writeAll("null");
        try writer.writeAll(",\n        \"" ++ comptime contractKey(json_version, "expectedBodyJson") ++ "\": ");
        if (assertion.expected_body_json) |b| {
            try writeJsonString(writer, b);
        } else try writer.writeAll("null");
        try writer.writeAll(",\n        \"" ++ comptime contractKey(json_version, "expectedHeaders") ++ "\": [");
        for (assertion.expected_headers.items, 0..) |h, j| {
            if (j > 0) try writer.writeAll(", ");
            try writer.writeAll("{\"name\": ");
            try writeJsonString(writer, h.name);
            try writer.writeAll(", \"value\": ");
            try writeJsonString(writer, h.value);
            try writer.writeByte('}');
        }
        try writer.writeAll("],");
        try writer.print("\n        \"" ++ comptime contractKey(json_version, "sourceLine") ++ "\": {d},", .{assertion.source_line});
        try writer.print("\n        \"" ++ comptime contractKey(json_version, "sourceColumn") ++ "\": {d}", .{assertion.source_column});
        try writer.writeAll("\n      }");
    }
    if (intent.assertions.items.len > 0) try writer.writeByte('\n');
    try writer.writeAll("    ]\n");
    try writer.writeAll("  },\n");
}

/// The `behaviors` list and its `behaviorsExhaustive` flag.
fn writeBehaviorsJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    if (contract.behaviors.items.len > 0) {
        try writer.writeAll("  \"behaviors\": [\n");
        for (contract.behaviors.items, 0..) |path, i| {
            if (i > 0) try writer.writeAll(",\n");
            try writer.writeAll("    {\n");
            try writer.writeAll("      \"method\": ");
            try writeJsonString(writer, path.route_method);
            try writer.writeAll(",\n");
            try writer.writeAll("      \"pattern\": ");
            try writeJsonString(writer, path.route_pattern);
            try writer.writeAll(",\n");
            // An unknown status is `null`; the parser reads it back as unknown.
            switch (path.response_status) {
                .known => |status| try writer.print("      \"status\": {d},\n", .{status}),
                .unknown => try writer.writeAll("      \"status\": null,\n"),
            }
            try writer.print("      \"" ++ comptime contractKey(json_version, "ioDepth") ++ "\": {d},\n", .{path.io_depth});
            try writeBoolField(writer, "      \"" ++ comptime contractKey(json_version, "failurePath") ++ "\": ", path.is_failure_path, ",\n");

            // conditions
            try writer.writeAll("      \"conditions\": [");
            for (path.conditions.items, 0..) |cond, j| {
                if (j > 0) try writer.writeAll(", ");
                try writer.writeAll("{\"kind\": ");
                try writeJsonString(writer, @tagName(cond.kind));
                if (cond.module) |m| {
                    try writer.writeAll(", \"module\": ");
                    try writeJsonString(writer, m);
                }
                if (cond.func) |f| {
                    try writer.writeAll(", \"func\": ");
                    try writeJsonString(writer, f);
                }
                if (cond.value) |v| {
                    try writer.writeAll(", \"value\": ");
                    try writeJsonString(writer, v);
                }
                try writer.writeByte('}');
            }
            try writer.writeAll("],\n");

            // io_sequence
            try writer.writeAll("      \"" ++ comptime contractKey(json_version, "ioSequence") ++ "\": [");
            for (path.io_sequence.items, 0..) |io, j| {
                if (j > 0) try writer.writeAll(", ");
                try writer.writeAll("{\"module\": ");
                try writeJsonString(writer, io.module);
                try writer.writeAll(", \"func\": ");
                try writeJsonString(writer, io.func);
                if (io.arg_signature) |sig| {
                    try writer.writeAll(", \"args\": ");
                    try writeJsonString(writer, sig);
                }
                try writer.writeByte('}');
            }
            try writer.writeAll("]\n");
            try writer.writeAll("    }");
        }
        try writer.writeAll("\n  ],\n");
    } else {
        try writer.writeAll("  \"behaviors\": [],\n");
    }
    try writeBoolField(writer, "  \"" ++ comptime contractKey(json_version, "behaviorsExhaustive") ++ "\": ", contract.behaviors_exhaustive, ",\n");
}

/// Per-spec discharge results emitted by the verifier (ZTS500/501/502). Empty
/// when every declared spec is satisfied.
fn writeSpecDiagnosticsJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "specDiagnostics") ++ "\": [");
    for (contract.spec_diagnostics.items, 0..) |d, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll("\n    {");
        try writer.writeAll("\n      \"kind\": ");
        try writeJsonString(writer, @tagName(d.kind));
        try writer.writeAll(",\n      \"code\": ");
        try writeJsonString(writer, d.kind.code());
        try writer.writeAll(",\n      \"" ++ comptime contractKey(json_version, "specName") ++ "\": ");
        try writeJsonString(writer, d.spec_name);
        if (d.function) |func| {
            try writer.writeAll(",\n      \"function\": ");
            try writeJsonString(writer, func);
        }
        if (d.incompatible_module) |module_name| {
            try writer.writeAll(",\n      \"" ++ comptime contractKey(json_version, "incompatibleModule") ++ "\": ");
            try writeJsonString(writer, module_name);
        }
        if (d.suggestion) |suggestion| {
            try writer.writeAll(",\n      \"suggestion\": ");
            try writeJsonString(writer, suggestion);
        }
        try writer.writeAll("\n    }");
    }
    if (contract.spec_diagnostics.items.len > 0) try writer.writeAll("\n  ");
    try writer.writeAll("],\n");
}

fn writeCostEnvelopeJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    envelope: *const contract_types.CostEnvelope,
) !void {
    try writer.writeAll("  \"" ++ comptime contractKey(json_version, "costEnvelope") ++ "\": {\n");
    try writer.writeAll("    \"total\": ");
    try writeBoundJson(writer, envelope.total);
    try writer.writeAll(",\n");
    try writer.writeAll("    \"" ++ comptime contractKey(json_version, "perModule") ++ "\": [");
    for (envelope.entries.items, 0..) |entry, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll("\n      { \"module\": ");
        try writeJsonString(writer, entry.module);
        try writer.writeAll(", \"bound\": ");
        try writeBoundJson(writer, entry.bound);
        try writer.writeAll(" }");
    }
    if (envelope.entries.items.len > 0) try writer.writeAll("\n    ");
    try writer.writeAll("]\n");
    try writer.writeAll("  },\n");
}

pub fn writeBoundJson(writer: anytype, bound: contract_types.Bound) !void {
    switch (bound) {
        .constant => |value| {
            try writer.print("{{ \"class\": \"constant\", \"value\": {d} }}", .{value});
        },
        .linear => |linear| {
            try writer.print("{{ \"class\": \"linear\", \"coefficient\": {d}, \"base\": {d}, \"source\": ", .{ linear.coefficient, linear.base });
            try writeProvenanceJson(writer, linear.source);
            try writer.writeAll(" }");
        },
        .unbounded => |source| {
            try writer.writeAll("{ \"class\": \"unbounded\", \"source\": ");
            try writeProvenanceJson(writer, source);
            try writer.writeAll(" }");
        },
    }
}

fn writeProvenanceJson(writer: anytype, provenance: contract_types.BoundProvenance) !void {
    try writer.print("{{ \"line\": {d}, \"column\": {d}, \"desc\": ", .{ provenance.line, provenance.column });
    try writeJsonString(writer, provenance.desc);
    try writer.writeAll(" }");
}

/// Emit the `extensions` section: per-specifier facts produced by partner
/// virtual-module manifests. Keys are stable (sorted) so contract diff stays
/// deterministic. Always emitted, even when empty, so downstream readers
/// don't need a presence check.
fn writeExtensionsJson(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    try writer.writeAll("  \"extensions\": {");
    if (contract.extensions.count() == 0) {
        try writer.writeAll("}");
        return;
    }

    var spec_prev: ?[]const u8 = null;
    var i: usize = 0;
    while (nextSortedKey(&contract.extensions, spec_prev)) |spec| : ({
        spec_prev = spec;
        i += 1;
    }) {
        const ext = contract.extensions.getPtr(spec).?;
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("\n    ");
        try writeJsonString(writer, spec);
        try writer.writeAll(": {\n      \"" ++ comptime contractKey(json_version, "egressEndpoints") ++ "\": ");
        try writeStringList(writer, ext.egress_endpoints.items);
        try writer.writeAll(",\n");
        try writeBoolField(writer, "      \"" ++ comptime contractKey(json_version, "egressDynamic") ++ "\": ", ext.egress_dynamic, ",\n");
        try writer.writeAll("      \"categories\": {");

        var tag_prev: ?[]const u8 = null;
        var j: usize = 0;
        while (nextSortedKey(&ext.categories, tag_prev)) |tag| : ({
            tag_prev = tag;
            j += 1;
        }) {
            const bucket = ext.categories.getPtr(tag).?;
            if (j > 0) try writer.writeAll(",");
            try writer.writeAll("\n        ");
            try writeJsonString(writer, tag);
            try writer.writeAll(": { \"literals\": ");
            try writeStringList(writer, bucket.literals.items);
            try writeBoolField(writer, ", \"dynamic\": ", bucket.dynamic, " }");
        }

        if (j > 0) try writer.writeAll("\n      ");
        try writer.writeAll("}");

        if (ext.contract_section) |section| {
            try writer.writeAll(",\n      \"" ++ comptime contractKey(json_version, "contractSection") ++ "\": ");
            try writeJsonString(writer, section);
        }

        try writer.writeAll("\n    }");
    }
    try writer.writeAll("\n  }");
}

/// Emit each partner-declared top-level section (one per extension with a
/// non-null `contract_section`). Each section is keyed by the partner's
/// chosen name and mirrors the source extension's category buckets, giving
/// partner audit tools parity with built-in sections such as `cache` without
/// forcing them to crawl the `extensions` namespace.
fn writePartnerContractSections(
    comptime json_version: JsonVersion,
    writer: anytype,
    contract: *const HandlerContract,
) !void {
    if (contract.extensions.count() == 0) return;

    var spec_prev: ?[]const u8 = null;
    while (nextSortedKey(&contract.extensions, spec_prev)) |spec| : (spec_prev = spec) {
        const ext = contract.extensions.getPtr(spec).?;
        const section = ext.contract_section orelse continue;

        try writer.writeAll(",\n  ");
        try writeJsonString(writer, section);
        try writer.writeAll(": {\n    \"" ++ comptime contractKey(json_version, "sourceSpecifier") ++ "\": ");
        try writeJsonString(writer, spec);
        try writer.writeAll(",\n    \"categories\": {");

        var tag_prev: ?[]const u8 = null;
        var j: usize = 0;
        while (nextSortedKey(&ext.categories, tag_prev)) |tag| : ({
            tag_prev = tag;
            j += 1;
        }) {
            const bucket = ext.categories.getPtr(tag).?;
            if (j > 0) try writer.writeAll(",");
            try writer.writeAll("\n      ");
            try writeJsonString(writer, tag);
            try writer.writeAll(": { \"literals\": ");
            try writeStringList(writer, bucket.literals.items);
            try writeBoolField(writer, ", \"dynamic\": ", bucket.dynamic, " }");
        }

        if (j > 0) try writer.writeAll("\n    ");
        try writer.writeAll("}\n  }");
    }
}

/// Return the lexicographically smallest key in `map` strictly greater than
/// `after` (or the smallest key when `after == null`). Allows deterministic
/// sorted emission without heap allocation.
fn nextSortedKey(map: anytype, after: ?[]const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var it = map.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (after) |prev| {
            if (!std.mem.lessThan(u8, prev, key)) continue;
        }
        if (best) |current| {
            if (std.mem.lessThan(u8, key, current)) best = key;
        } else {
            best = key;
        }
    }
    return best;
}

fn writeApiParamJson(writer: anytype, param: *const ApiParamInfo) !void {
    try writer.writeAll("\n          {\n");
    try writer.writeAll("            \"name\": ");
    try writeJsonString(writer, param.name);
    try writer.writeAll(",\n");
    try writer.writeAll("            \"location\": ");
    try writeJsonString(writer, param.location);
    try writer.writeAll(",\n");
    try writeBoolField(writer, "            \"required\": ", param.required, ",\n");
    try writer.writeAll("            \"schema\": ");
    try writer.writeAll(param.schema_json);
    try writer.writeAll("\n          }");
}

fn writeApiBodyJson(comptime json_version: JsonVersion, writer: anytype, body: *const ApiBodyInfo) !void {
    try writer.writeAll("\n          {\n");
    try writer.writeAll("            \"" ++ comptime contractKey(json_version, "contentType") ++ "\": ");
    if (body.content_type) |content_type| {
        try writeJsonString(writer, content_type);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writer.writeAll("            \"" ++ comptime contractKey(json_version, "schemaRef") ++ "\": ");
    if (body.schema.schemaRef()) |schema_ref| {
        try writeJsonString(writer, schema_ref);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writer.writeAll("            \"schema\": ");
    if (body.schema.schemaJson()) |schema_json| {
        try writer.writeAll(schema_json);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writeBoolField(writer, "            \"dynamic\": ", body.schema.isDynamic(), "\n");
    try writer.writeAll("          }");
}

fn writeApiResponseJson(comptime json_version: JsonVersion, writer: anytype, response: *const ApiResponseInfo) !void {
    try writer.writeAll("\n          {\n");
    try writer.writeAll("            \"status\": ");
    if (response.status) |status| {
        try writer.print("{d}", .{status});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writer.writeAll("            \"" ++ comptime contractKey(json_version, "contentType") ++ "\": ");
    if (response.content_type) |content_type| {
        try writeJsonString(writer, content_type);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writer.writeAll("            \"" ++ comptime contractKey(json_version, "schemaRef") ++ "\": ");
    if (response.schema.schemaRef()) |schema_ref| {
        try writeJsonString(writer, schema_ref);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writer.writeAll("            \"schema\": ");
    if (response.schema.schemaJson()) |schema_json| {
        try writer.writeAll(schema_json);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\n");
    try writeBoolField(writer, "            \"dynamic\": ", response.schema.isDynamic(), "\n");
    try writer.writeAll("          }");
}

/// Emit every boolean field of `HandlerProperties` using the selected wire
/// spelling. Version 1 uses `HandlerProperties.camelKeyFor`; version 2 uses
/// the struct's snake_case field name. `max_io_depth` is emitted separately.
fn writeBooleanProperties(
    comptime json_version: JsonVersion,
    p: contract_types.HandlerProperties,
    writer: anytype,
) !void {
    inline for (@typeInfo(contract_types.HandlerProperties).@"struct".field_names) |field| {
        if (@FieldType(contract_types.HandlerProperties, field) == bool) {
            const key = comptime switch (json_version) {
                .v1 => contract_types.HandlerProperties.camelKeyFor(field) orelse
                    @compileError("missing HandlerProperties camel-case key: " ++ field),
                .v2 => field,
            };
            try writeBoolField(writer, "    \"" ++ key ++ "\": ", @field(p, field), ",\n");
        }
    }
}

fn contractKey(comptime json_version: JsonVersion, comptime v1_key: []const u8) []const u8 {
    comptime {
        if (json_version == .v1) return v1_key;
        return camelToSnake(v1_key);
    }
}

fn camelToSnake(comptime camel: []const u8) []const u8 {
    comptime {
        var uppercase_count: usize = 0;
        for (camel) |byte| {
            if (std.ascii.isUpper(byte)) uppercase_count += 1;
        }

        var buffer: [camel.len + uppercase_count]u8 = undefined;
        var len: usize = 0;
        for (camel) |byte| {
            if (std.ascii.isUpper(byte)) {
                buffer[len] = '_';
                len += 1;
                buffer[len] = std.ascii.toLower(byte);
            } else {
                buffer[len] = byte;
            }
            len += 1;
        }
        const result = buffer[0..len].*;
        return &result;
    }
}

fn expectSnakeCaseKeys(value: *const std.json.Value, visited: *usize) !void {
    switch (value.*) {
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                visited.* += 1;
                for (entry.key_ptr.*) |byte| {
                    try std.testing.expect(
                        std.ascii.isLower(byte) or
                            std.ascii.isDigit(byte) or
                            byte == '_',
                    );
                }
                try expectSnakeCaseKeys(entry.value_ptr, visited);
            }
        },
        .array => |array| for (array.items) |*item| {
            try expectSnakeCaseKeys(item, visited);
        },
        else => {},
    }
}

fn writeTestContractJson(
    allocator: std.mem.Allocator,
    contract: *const HandlerContract,
    comptime json_version: JsonVersion,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    switch (json_version) {
        .v1 => try writeContractJson(contract, &output.writer),
        .v2 => try writeContractJsonV2(contract, &output.writer),
    }
    return output.toOwnedSlice();
}

fn appendTestString(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    value: []const u8,
) !void {
    const owned = try allocator.dupe(u8, value);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
}

fn appendTestFunction(
    allocator: std.mem.Allocator,
    contract: *HandlerContract,
) !void {
    const module = try allocator.dupe(u8, "fetch");
    errdefer allocator.free(module);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try appendTestString(allocator, &names, "fetch");
    try contract.functions.append(allocator, .{ .module = module, .names = names });
}
fn populateVersionTwoTestContract(
    allocator: std.mem.Allocator,
    contract: *HandlerContract,
) !void {
    contract.version = 2;
    contract.handler.line = 7;
    contract.handler.column = 3;
    contract.source_identity = .{
        .core_grammar_hash = @as([32]u8, @splat(0x11)),
        .semantics_hash = @as([32]u8, @splat(0x22)),
    };
    {
        const route_pattern = try allocator.dupe(u8, "/orders/:id");
        errdefer allocator.free(route_pattern);
        try contract.routes.append(allocator, .{
            .pattern = route_pattern,
            .route_type = "exact",
            .field = "path",
            .status = 202,
            .content_type = "application/json",
        });
    }
    try appendTestString(allocator, &contract.modules, "zttp:fetch");
    try appendTestFunction(allocator, contract);
    try appendTestString(allocator, &contract.env.literal, "ORDERS_TOKEN");
    contract.env.dynamic = true;
    try appendTestString(allocator, &contract.egress.endpoints, "api.example.com");
    try appendTestString(allocator, &contract.egress.urls, "https://api.example.com/orders");
    contract.egress.dynamic = true;
    try appendTestString(allocator, &contract.cache.namespaces, "orders");
    contract.cache.dynamic = true;
    {
        var tables: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (tables.items) |table| allocator.free(table);
            tables.deinit(allocator);
        }
        try appendTestString(allocator, &tables, "orders");
        const name = try allocator.dupe(u8, "findOrder");
        errdefer allocator.free(name);
        const statement = try allocator.dupe(u8, "SELECT id FROM orders WHERE id = :id");
        errdefer allocator.free(statement);
        try contract.sql.queries.append(allocator, .{
            .name = name,
            .statement = statement,
            .operation = "select",
            .tables = tables,
        });
    }
    contract.sql.dynamic = true;
    {
        var schema_refs: std.ArrayList([]const u8) = .empty;
        try appendTestString(allocator, &schema_refs, "OrderCreate");

        var path_params: std.ArrayList(contract_types.ApiParamInfo) = .empty;
        try path_params.append(allocator, .{
            .name = try allocator.dupe(u8, "id"),
            .location = "path",
            .required = true,
            .schema_json = try allocator.dupe(u8, "{\"type\":\"string\"}"),
        });

        var query_params: std.ArrayList(contract_types.ApiParamInfo) = .empty;
        try query_params.append(allocator, .{
            .name = try allocator.dupe(u8, "expand"),
            .location = "query",
            .required = false,
            .schema_json = try allocator.dupe(u8, "{\"type\":\"boolean\"}"),
        });

        var header_params: std.ArrayList(contract_types.ApiParamInfo) = .empty;
        try header_params.append(allocator, .{
            .name = try allocator.dupe(u8, "x-request-id"),
            .location = "header",
            .required = false,
            .schema_json = try allocator.dupe(u8, "{\"type\":\"string\"}"),
        });

        var request_bodies: std.ArrayList(contract_types.ApiBodyInfo) = .empty;
        try request_bodies.append(allocator, .{
            .content_type = try allocator.dupe(u8, "application/json"),
            .schema = .{ .ref = try allocator.dupe(u8, "OrderCreate") },
        });

        var responses: std.ArrayList(contract_types.ApiResponseInfo) = .empty;
        try responses.append(allocator, .{
            .status = 201,
            .content_type = try allocator.dupe(u8, "application/json"),
            .schema = .{ .ref = try allocator.dupe(u8, "Order") },
        });

        try contract.api.routes.append(allocator, .{
            .method = try allocator.dupe(u8, "POST"),
            .path = try allocator.dupe(u8, "/orders/:id"),
            .request_schema_refs = schema_refs,
            .request_schema_dynamic = false,
            .requires_bearer = true,
            .requires_jwt = false,
            .path_params = path_params,
            .query_params = query_params,
            .header_params = header_params,
            .query_params_dynamic = false,
            .header_params_dynamic = false,
            .request_bodies = request_bodies,
            .request_bodies_dynamic = false,
            .responses = responses,
            .responses_dynamic = false,
        });

        try contract.api.schemas.append(allocator, .{
            .name = try allocator.dupe(u8, "Order"),
            .schema_json = try allocator.dupe(u8, "{\"type\":\"object\"}"),
        });
        contract.api.auth = .{ .bearer = true, .jwt = false };
    }

    contract.verification = .{
        .exhaustive_returns = true,
        .results_safe = true,
        .unreachable_code = false,
        .bytecode_verified = true,
    };
    contract.properties = .{
        .pure = false,
        .read_only = false,
        .stateless = false,
        .retry_safe = true,
        .deterministic = true,
        .has_egress = true,
        .idempotent = true,
        .max_io_depth = 2,
        .fault_covered = true,
        .result_safe = true,
        .optional_safe = true,
        .canonical = true,
        .cost_bounded = true,
    };
    try appendTestString(allocator, &contract.declared_specs, "retry_safe");
    try appendTestString(allocator, &contract.declared_specs, "idempotent");

    var capabilities = CapabilityMatrix.empty;
    capabilities.items[0] = .clock;
    capabilities.len = 1;
    capabilities.hash[0] = 1;
    contract.capabilities = capabilities;
    var capability_budget = CapabilityMatrix.empty;
    capability_budget.items[0] = .network;
    capability_budget.len = 1;
    contract.capability_budget = capability_budget;
}

test "version 2 writes only snake_case keys" {
    const allocator = std.testing.allocator;
    var contract = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);
    try populateVersionTwoTestContract(allocator, &contract);

    const output = try writeTestContractJson(allocator, &contract, .v2);
    defer allocator.free(output);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, output, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.TestUnexpectedResult,
    };
    const version = root.get("version") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 2), version.integer);

    var visited: usize = 0;
    try expectSnakeCaseKeys(&parsed.value, &visited);
    // Measured from the populated retained fixture after the aot removal.
    try std.testing.expect(visited >= 132);
}

test "version 1 keeps its version and camelCase keys" {
    const allocator = std.testing.allocator;
    var contract = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);
    contract.version = 1;

    const output = try writeTestContractJson(allocator, &contract, .v1);
    defer allocator.free(output);
    try std.testing.expect(std.mem.find(u8, output, "\"version\": 1") != null);
    try std.testing.expect(std.mem.find(u8, output, "\"sourceIdentity\": {") != null);
}

fn collectJsonKeys(
    allocator: std.mem.Allocator,
    value: *const std.json.Value,
    out: *std.ArrayList([]const u8),
) !void {
    switch (value.*) {
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                try out.append(allocator, entry.key_ptr.*);
                try collectJsonKeys(allocator, entry.value_ptr, out);
            }
        },
        .array => |array| for (array.items) |*item| {
            try collectJsonKeys(allocator, item, out);
        },
        // exhaustive: a scalar carries no keys, so there is nothing here to
        // collect and nothing this walk owes it.
        else => {},
    }
}

fn keysOf(
    allocator: std.mem.Allocator,
    contract: *const HandlerContract,
    comptime json_version: JsonVersion,
    parsed_out: *std.json.Parsed(std.json.Value),
    keys_out: *std.ArrayList([]const u8),
) !void {
    const output = try writeTestContractJson(allocator, contract, json_version);
    defer allocator.free(output);
    parsed_out.* = try std.json.parseFromSlice(std.json.Value, allocator, output, .{});
    try collectJsonKeys(allocator, &parsed_out.value, keys_out);
}

test "version 1 never emits a snake_case key" {
    // Version 1 and version 2 are one traversal parameterized by a comptime
    // key mapping, not two writers, so the promise that version 1 is frozen
    // rests on tests rather than on the two never sharing a line. The goldens
    // pin the bytes of four fixture handlers; this pins the CONVENTION over a
    // contract populated across every section, which is what an accidental
    // `contractKey(.v1, ...)` typo would break first.
    const allocator = std.testing.allocator;
    var contract = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);
    try populateVersionTwoTestContract(allocator, &contract);
    contract.version = 1;

    var parsed: std.json.Parsed(std.json.Value) = undefined;
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(allocator);
    try keysOf(allocator, &contract, .v1, &parsed, &keys);
    defer parsed.deinit();

    for (keys.items) |key| {
        if (std.mem.findScalar(u8, key, '_') != null) {
            std.debug.print("version 1 emitted a snake_case key: {s}\n", .{key});
            return error.VersionOneKeyWentSnakeCase;
        }
    }
    // The floor: a walk that visited nothing would satisfy the loop above.
    try std.testing.expect(keys.items.len >= 50);
}

test "version 2's key set is exactly the snake_case image of version 1's" {
    // The other half of the same guard. A key added to one version and not the
    // other, or mapped to a name the reverse mapping does not produce, fails
    // here rather than reaching a client as a field it cannot find.
    const allocator = std.testing.allocator;
    var contract = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer contract.deinit(allocator);
    try populateVersionTwoTestContract(allocator, &contract);

    var v1_parsed: std.json.Parsed(std.json.Value) = undefined;
    var v1_keys: std.ArrayList([]const u8) = .empty;
    defer v1_keys.deinit(allocator);
    try keysOf(allocator, &contract, .v1, &v1_parsed, &v1_keys);
    defer v1_parsed.deinit();

    var v2_parsed: std.json.Parsed(std.json.Value) = undefined;
    var v2_keys: std.ArrayList([]const u8) = .empty;
    defer v2_keys.deinit(allocator);
    try keysOf(allocator, &contract, .v2, &v2_parsed, &v2_keys);
    defer v2_parsed.deinit();

    try std.testing.expectEqual(v1_keys.items.len, v2_keys.items.len);
    // Measured from the populated retained fixture after the aot removal.
    try std.testing.expect(v1_keys.items.len >= 132);

    // Document order is the same traversal on both sides, so the images line
    // up index for index and a mismatch names the key that moved.
    for (v1_keys.items, v2_keys.items) |v1_key, v2_key| {
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(allocator);
        for (v1_key) |byte| {
            if (std.ascii.isUpper(byte)) {
                try expected.append(allocator, '_');
                try expected.append(allocator, std.ascii.toLower(byte));
            } else {
                try expected.append(allocator, byte);
            }
        }
        if (!std.mem.eql(u8, expected.items, v2_key)) {
            std.debug.print(
                "key mismatch: version 1 `{s}` maps to `{s}`, version 2 emitted `{s}`\n",
                .{ v1_key, expected.items, v2_key },
            );
            return error.VersionKeySetsDisagree;
        }
    }
}

test "version 2 round-trips a populated contract field for field" {
    const allocator = std.testing.allocator;
    var original = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer original.deinit(allocator);
    try populateVersionTwoTestContract(allocator, &original);

    const version_one_before = try writeTestContractJson(allocator, &original, .v1);
    defer allocator.free(version_one_before);
    const version_two = try writeTestContractJson(allocator, &original, .v2);
    defer allocator.free(version_two);

    var parsed = try contract_json_parser.parseFromJson(allocator, version_two);
    defer parsed.deinit(allocator);
    const version_one_after = try writeTestContractJson(allocator, &parsed, .v1);
    defer allocator.free(version_one_after);

    try std.testing.expectEqualStrings(version_one_before, version_one_after);
    try std.testing.expectEqual(contract_types.CoreProfile.model_1, parsed.source_identity.core_profile);
    try std.testing.expectEqualSlices(u8, &original.source_identity.core_grammar_hash, &parsed.source_identity.core_grammar_hash);
    try std.testing.expectEqualSlices(u8, &original.source_identity.semantics_hash, &parsed.source_identity.semantics_hash);
    try std.testing.expectEqualStrings("orders", parsed.cache.namespaces.items[0]);
    try std.testing.expect(parsed.cache.dynamic);
    try std.testing.expectEqual(@as(usize, 1), parsed.sql.queries.items.len);
    try std.testing.expectEqualStrings("findOrder", parsed.sql.queries.items[0].name);
    try std.testing.expectEqualStrings("SELECT id FROM orders WHERE id = :id", parsed.sql.queries.items[0].statement);
    try std.testing.expectEqualStrings("select", parsed.sql.queries.items[0].operation);
    try std.testing.expectEqualStrings("orders", parsed.sql.queries.items[0].tables.items[0]);
    try std.testing.expect(parsed.sql.dynamic);
    try std.testing.expect(parsed.verification.?.exhaustive_returns);
    try std.testing.expect(parsed.verification.?.results_safe);
    try std.testing.expect(!parsed.verification.?.unreachable_code);
    try std.testing.expect(parsed.verification.?.bytecode_verified);
}

test "env.public is written only when it is non-empty and survives a round trip" {
    const allocator = std.testing.allocator;
    var empty = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer empty.deinit(allocator);
    const without = try writeTestContractJson(allocator, &empty, .v2);
    defer allocator.free(without);
    try std.testing.expect(std.mem.find(u8, without, "\"public\"") == null);

    var original = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer original.deinit(allocator);
    try appendTestString(allocator, &original.env.literal, "APP_NAME");
    try appendTestString(allocator, &original.env.public, "APP_NAME");
    try appendTestString(allocator, &original.env.public, "PORT");
    inline for (.{ .v1, .v2 }) |style| {
        const written = try writeTestContractJson(allocator, &original, style);
        defer allocator.free(written);
        try std.testing.expect(std.mem.find(u8, written, "\"public\": [\"APP_NAME\", \"PORT\"]") != null);
        const env_object =
            "  \"env\": {\n    \"literal\": [\"APP_NAME\"],\n    \"dynamic\": false,\n" ++
            "    \"public\": [\"APP_NAME\", \"PORT\"]\n  },\n";
        try std.testing.expect(std.mem.find(u8, written, env_object) != null);

        var parsed = try contract_json_parser.parseFromJson(allocator, written);
        defer parsed.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), parsed.env.public.items.len);
        try std.testing.expectEqualStrings("APP_NAME", parsed.env.public.items[0]);
        try std.testing.expectEqualStrings("PORT", parsed.env.public.items[1]);
    }
}

/// The `faultCoverage` object of a written contract, in either key style. The
/// whole document does not round-trip from an empty contract, because a decoded
/// sandbox recomputes its capability hash, so these tests compare this slice.
fn faultCoverageSection(bytes: []const u8) ![]const u8 {
    const start = std.mem.find(u8, bytes, "\"faultCoverage\"") orelse
        std.mem.find(u8, bytes, "\"fault_coverage\"") orelse return error.TestUnexpectedResult;
    const end = std.mem.findPos(u8, bytes, start, "\n  },") orelse return error.TestUnexpectedResult;
    return bytes[start..end];
}

test "a fault coverage record with unseen calls round-trips to the same isCovered" {
    const allocator = std.testing.allocator;
    const versions = [_]JsonVersion{ .v1, .v2 };
    inline for (versions) |json_version| {
        var original = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
        defer original.deinit(allocator);
        // Every counted site is covered, yet one failable call sits on no path.
        original.fault_coverage = .{
            .total_failable = 2,
            .covered = 2,
            .warnings = 0,
            .unseen_calls = 1,
            .analysis_complete = true,
        };
        const written = try writeTestContractJson(allocator, &original, json_version);
        defer allocator.free(written);
        try std.testing.expect(std.mem.find(u8, written, ": false\n  },\n") != null);

        var parsed = try contract_json_parser.parseFromJson(allocator, written);
        defer parsed.deinit(allocator);
        try std.testing.expect(!parsed.fault_coverage.?.isCovered());

        const rewritten = try writeTestContractJson(allocator, &parsed, json_version);
        defer allocator.free(rewritten);
        try std.testing.expectEqualStrings(try faultCoverageSection(written), try faultCoverageSection(rewritten));
    }
}

test "a fault coverage record with an incomplete analysis writes isCovered false" {
    const allocator = std.testing.allocator;
    var original = contract_types.emptyContract(try allocator.dupe(u8, "handler.ts"));
    defer original.deinit(allocator);
    original.fault_coverage = .{
        .total_failable = 1,
        .covered = 1,
        .warnings = 0,
        .analysis_complete = false,
    };
    const written = try writeTestContractJson(allocator, &original, .v2);
    defer allocator.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"is_covered\": false") != null);

    var parsed = try contract_json_parser.parseFromJson(allocator, written);
    defer parsed.deinit(allocator);
    const rewritten = try writeTestContractJson(allocator, &parsed, .v2);
    defer allocator.free(rewritten);
    try std.testing.expectEqualStrings(try faultCoverageSection(written), try faultCoverageSection(rewritten));
}

test "a decoded fault coverage record without isCovered counts as complete" {
    const allocator = std.testing.allocator;
    const json =
        \\{ "version": 1, "handler": { "path": "h.ts", "line": 1, "column": 1 },
        \\  "faultCoverage": { "totalFailable": 1, "covered": 1, "warnings": 0 } }
    ;
    var parsed = try contract_json_parser.parseFromJson(allocator, json);
    defer parsed.deinit(allocator);
    try std.testing.expect(parsed.fault_coverage.?.analysis_complete);
    try std.testing.expect(parsed.fault_coverage.?.isCovered());
}

test "a decoded zero-site fault coverage record keeps the verdict the writer stamped" {
    const allocator = std.testing.allocator;
    const holds =
        \\{ "version": 1, "handler": { "path": "h.ts", "line": 1, "column": 1 },
        \\  "faultCoverage": { "totalFailable": 0, "covered": 0, "warnings": 0, "isCovered": true } }
    ;
    var parsed_holds = try contract_json_parser.parseFromJson(allocator, holds);
    defer parsed_holds.deinit(allocator);
    try std.testing.expect(parsed_holds.fault_coverage.?.isCovered());

    // A version 4 writer stamped false for zero sites. The decoded record
    // must not turn that into a claim.
    const stamped_false =
        \\{ "version": 1, "handler": { "path": "h.ts", "line": 1, "column": 1 },
        \\  "faultCoverage": { "totalFailable": 0, "covered": 0, "warnings": 0, "isCovered": false } }
    ;
    var parsed_false = try contract_json_parser.parseFromJson(allocator, stamped_false);
    defer parsed_false.deinit(allocator);
    try std.testing.expect(!parsed_false.fault_coverage.?.isCovered());
}

test "source identity rejects unknown profiles and malformed hashes" {
    const allocator = std.testing.allocator;
    const unknown_profile =
        \\{"version":2,"handler":{"path":"handler.ts","line":1,"column":0},"source_identity":{"core_profile_id":"zts-advanced-1","core_grammar_hash":"1111111111111111111111111111111111111111111111111111111111111111","semantics_hash":"2222222222222222222222222222222222222222222222222222222222222222","frontend":null}}
    ;
    try std.testing.expectError(error.InvalidJson, contract_json_parser.parseFromJson(allocator, unknown_profile));

    const malformed_hash =
        \\{"version":2,"handler":{"path":"handler.ts","line":1,"column":0},"source_identity":{"core_profile_id":"zts-model-1","core_grammar_hash":"not-a-hash","semantics_hash":"2222222222222222222222222222222222222222222222222222222222222222","frontend":null}}
    ;
    try std.testing.expectError(error.InvalidJson, contract_json_parser.parseFromJson(allocator, malformed_hash));
}
