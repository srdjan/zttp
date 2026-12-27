//! Comparison of the API schema of one route in two contracts: parameters,
//! request bodies, responses, and the auth requirements.

const std = @import("std");
const handler_contract = @import("zts-contracts").handler_contract;
const contract_types = @import("zts-contracts").contract_types;
const ApiRouteInfo = handler_contract.ApiRouteInfo;
const containsString = handler_contract.containsString;
const eqlOptionalString = contract_types.eqlOptionalString;

pub const ApiResponseChange = enum {
    unchanged,
    additive,
    breaking,
    dynamic,
};

pub fn compareApiRouteResponse(
    allocator: std.mem.Allocator,
    old: *const ApiRouteInfo,
    new: *const ApiRouteInfo,
    old_schemas: []const handler_contract.ApiSchemaInfo,
    new_schemas: []const handler_contract.ApiSchemaInfo,
) !ApiResponseChange {
    var change = try compareApiParams(allocator, old.query_params.items, new.query_params.items);
    change = mergeApiChange(change, try compareApiParams(allocator, old.header_params.items, new.header_params.items));
    // path_params were never compared, so a path parameter's validation schema
    // could change (or a path param be added/removed) and read as unchanged.
    change = mergeApiChange(change, try compareApiParams(allocator, old.path_params.items, new.path_params.items));
    change = mergeApiChange(change, try compareRequestBodies(allocator, old, new, old_schemas, new_schemas));
    change = mergeApiChange(change, try compareResponses(allocator, old, new, old_schemas, new_schemas));
    // An auth guard change is unambiguously breaking in both directions: dropping
    // requiresBearer/requiresJwt lets previously-401 requests through, and adding
    // one 401s existing callers. These were never compared, so an auth guard
    // could be removed and the change certified equivalent.
    if (old.requires_bearer != new.requires_bearer or old.requires_jwt != new.requires_jwt) {
        change = mergeApiChange(change, .breaking);
    }
    return change;
}

fn mergeApiChange(current: ApiResponseChange, next: ApiResponseChange) ApiResponseChange {
    if (current == .breaking or next == .breaking) return .breaking;
    if (current == .dynamic or next == .dynamic) return .dynamic;
    if (current == .additive or next == .additive) return .additive;
    return .unchanged;
}

fn compareApiParams(
    allocator: std.mem.Allocator,
    old_items: []const handler_contract.ApiParamInfo,
    new_items: []const handler_contract.ApiParamInfo,
) !ApiResponseChange {
    var has_addition = false;
    for (old_items) |old_item| {
        const new_item = findApiParam(new_items, old_item.name) orelse return .breaking;
        if (!std.mem.eql(u8, old_item.location, new_item.location)) return .breaking;
        if (old_item.required and !new_item.required) {
            has_addition = true;
        } else if (!old_item.required and new_item.required) {
            return .breaking;
        }
        const schema_change = try compareSchemaJson(allocator, old_item.schema_json, new_item.schema_json, .request);
        if (schema_change == .breaking or schema_change == .dynamic) return .breaking;
        if (schema_change == .additive) has_addition = true;
    }
    for (new_items) |new_item| {
        if (findApiParam(old_items, new_item.name) == null) {
            // A newly-added *required* query/header param breaks existing
            // callers that don't send it; only a new optional param is purely
            // additive.
            if (new_item.required) return .breaking;
            has_addition = true;
        }
    }
    return if (has_addition) .additive else .unchanged;
}

fn findApiParam(items: []const handler_contract.ApiParamInfo, name: []const u8) ?*const handler_contract.ApiParamInfo {
    for (items) |*item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

fn compareRequestBodies(
    allocator: std.mem.Allocator,
    old: *const ApiRouteInfo,
    new: *const ApiRouteInfo,
    old_schemas: []const handler_contract.ApiSchemaInfo,
    new_schemas: []const handler_contract.ApiSchemaInfo,
) !ApiResponseChange {
    {
        // Same lost-provability rule as compareResponses: only a request body
        // that went from provable to unprovable is breaking; one that was always
        // dynamic (unchanged) is not a new regression.
        const old_dyn = old.request_bodies_dynamic or old.request_schema_dynamic;
        const new_dyn = new.request_bodies_dynamic or new.request_schema_dynamic;
        if (old_dyn or new_dyn) {
            return if (new_dyn and !old_dyn) .dynamic else .unchanged;
        }
    }

    if (old.request_bodies.items.len == 0 and new.request_bodies.items.len == 0) {
        if (old.request_schema_refs.items.len != new.request_schema_refs.items.len) return .breaking;
        var has_addition = false;
        for (old.request_schema_refs.items) |schema_ref| {
            if (!containsString(new.request_schema_refs.items, schema_ref)) return .breaking;
            // The ref name still matches; also resolve both to their schema
            // definitions and deep-compare the shape contravariantly, so a
            // mutated shared schema (e.g. a newly-required field) is not missed.
            const old_def = resolveRefSchema(old_schemas, schema_ref);
            const new_def = resolveRefSchema(new_schemas, schema_ref);
            if (old_def != null and new_def != null) {
                const shape = try compareSchemaJson(allocator, old_def.?, new_def.?, .request);
                if (shape == .breaking) return .breaking;
                if (shape == .dynamic) return .dynamic;
                if (shape == .additive) has_addition = true;
            }
        }
        return if (has_addition) .additive else .unchanged;
    }

    if (old.request_bodies.items.len != new.request_bodies.items.len) return .breaking;
    if (old.request_bodies.items.len == 0) return .unchanged;

    var has_addition = false;
    for (old.request_bodies.items) |old_body| {
        const new_body = findRequestBody(new.request_bodies.items, old_body.content_type) orelse return .breaking;
        if (!eqlOptionalString(old_body.content_type, new_body.content_type)) return .breaking;
        const schema_change = try compareSchemaSpecs(allocator, old_body.schema, new_body.schema, old_schemas, new_schemas, .request);
        if (schema_change == .breaking) return .breaking;
        if (schema_change == .dynamic) return .dynamic;
        if (schema_change == .additive) has_addition = true;
    }

    return if (has_addition) .additive else .unchanged;
}

/// Resolve a schema ref name to its JSON definition in `schemas`, or null.
fn resolveRefSchema(schemas: []const handler_contract.ApiSchemaInfo, ref: []const u8) ?[]const u8 {
    for (schemas) |s| {
        if (std.mem.eql(u8, s.name, ref)) return s.schema_json;
    }
    return null;
}

fn findRequestBody(items: []const handler_contract.ApiBodyInfo, content_type: ?[]const u8) ?*const handler_contract.ApiBodyInfo {
    for (items) |*item| {
        if (eqlOptionalString(item.content_type, content_type)) return item;
    }
    return null;
}

fn compareResponses(
    allocator: std.mem.Allocator,
    old: *const ApiRouteInfo,
    new: *const ApiRouteInfo,
    old_schemas: []const handler_contract.ApiSchemaInfo,
    new_schemas: []const handler_contract.ApiSchemaInfo,
) !ApiResponseChange {
    {
        const old_dyn = responsesDynamic(old);
        const new_dyn = responsesDynamic(new);
        if (old_dyn or new_dyn) {
            // `.dynamic` means LOST provability (was provable, now unprovable) -
            // that cannot be certified equivalent and is breaking. A response
            // that was ALREADY unprovable and stays so is not a NEW regression,
            // so an unchanged computed-response handler must not classify as
            // breaking on an unrelated edit (that broke `dev --prove` hot-swap,
            // `prove`, and the expert receipt for every dynamic
            // handler). Gaining provability (old dynamic, new not) is also safe.
            return if (new_dyn and !old_dyn) .dynamic else .unchanged;
        }
    }
    if (old.responses.items.len != new.responses.items.len) return .breaking;

    var has_addition = false;
    for (old.responses.items) |old_response| {
        const new_response = findResponse(new.responses.items, old_response.status, old_response.content_type) orelse return .breaking;
        const schema_change = try compareSchemaSpecs(allocator, old_response.schema, new_response.schema, old_schemas, new_schemas, .response);
        if (schema_change == .breaking) return .breaking;
        if (schema_change == .dynamic) return .dynamic;
        if (schema_change == .additive) has_addition = true;
    }

    return if (has_addition) .additive else .unchanged;
}

/// True when the route lost track of its responses (`responses_dynamic`) or
/// when any listed response has a dynamic schema.
fn responsesDynamic(route: *const ApiRouteInfo) bool {
    if (route.responses_dynamic) return true;
    for (route.responses.items) |response| {
        if (response.schema.isDynamic()) return true;
    }
    return false;
}

fn findResponse(
    items: []const handler_contract.ApiResponseInfo,
    status: ?u16,
    content_type: ?[]const u8,
) ?*const handler_contract.ApiResponseInfo {
    for (items) |*item| {
        if (item.status == status and eqlOptionalString(item.content_type, content_type)) return item;
    }
    return null;
}

const SchemaDirection = enum {
    /// Covariant output (API response): adding fields is additive; removing or
    /// altering existing fields is breaking.
    response,
    /// Contravariant input (API request body / params): adding a required field
    /// or tightening an optional field to required is breaking; adding an
    /// optional field or relaxing a required field to optional is additive.
    request,
};

/// Compare two body schemas via exhaustive variant matching. Mixed-shape
/// pairs (one ref, one inline_json) and asymmetric none/something pairs
/// degrade to `.dynamic` rather than `.breaking`, matching the prior
/// behavior where one absent field signaled "cannot prove a structural diff".
fn compareSchemaSpecs(
    allocator: std.mem.Allocator,
    old_schema: handler_contract.SchemaSpec,
    new_schema: handler_contract.SchemaSpec,
    old_schemas: []const handler_contract.ApiSchemaInfo,
    new_schemas: []const handler_contract.ApiSchemaInfo,
    direction: SchemaDirection,
) !ApiResponseChange {
    return switch (old_schema) {
        // Old schema was already unprovable: comparing against it can never
        // certify equivalence, but it is not a NEW lost-provability regression
        // regardless of the new side, so it must not read as breaking.
        // (Lost provability is caught by the `old .ref/.inline_json -> new
        // .dynamic` arms below, which still return `.dynamic`.)
        .dynamic => .unchanged,
        .none => switch (new_schema) {
            .none => .unchanged,
            .ref, .inline_json => .dynamic,
            .dynamic => .dynamic,
        },
        .ref => |old_ref| switch (new_schema) {
            .ref => |new_ref| blk: {
                // Resolve both refs to their schema definitions and deep-compare
                // the shape; comparing ref names alone misses a mutated shared
                // schema definition (a false-safe on the equivalence receipt).
                const old_def = resolveRefSchema(old_schemas, old_ref);
                const new_def = resolveRefSchema(new_schemas, new_ref);
                if (old_def != null and new_def != null) {
                    break :blk try compareSchemaJson(allocator, old_def.?, new_def.?, direction);
                }
                // A ref that cannot be resolved falls back to name equality.
                break :blk if (std.mem.eql(u8, old_ref, new_ref)) .unchanged else .breaking;
            },
            .none, .inline_json => .dynamic,
            .dynamic => .dynamic,
        },
        .inline_json => |old_json| switch (new_schema) {
            .inline_json => |new_json| try compareSchemaJson(allocator, old_json, new_json, direction),
            .none, .ref => .dynamic,
            .dynamic => .dynamic,
        },
    };
}

fn compareSchemaJson(
    allocator: std.mem.Allocator,
    old_json: []const u8,
    new_json: []const u8,
    direction: SchemaDirection,
) !ApiResponseChange {
    if (std.mem.eql(u8, old_json, new_json)) return .unchanged;

    var old_parsed = std.json.parseFromSlice(std.json.Value, allocator, old_json, .{}) catch return .breaking;
    defer old_parsed.deinit();
    var new_parsed = std.json.parseFromSlice(std.json.Value, allocator, new_json, .{}) catch return .breaking;
    defer new_parsed.deinit();

    return compareSchemaValue(old_parsed.value, new_parsed.value, direction);
}

fn compareSchemaValue(
    old_value: std.json.Value,
    new_value: std.json.Value,
    direction: SchemaDirection,
) ApiResponseChange {
    return switch (old_value) {
        .object => |old_obj| switch (new_value) {
            .object => |new_obj| blk: {
                const old_type = getSchemaString(old_obj, "type");
                const new_type = getSchemaString(new_obj, "type");
                if (!eqlOptionalString(old_type, new_type)) break :blk .breaking;
                if (old_type != null and std.mem.eql(u8, old_type.?, "object")) {
                    break :blk compareObjectSchema(old_obj, new_obj, direction);
                }
                break :blk if (jsonValueEqual(old_value, new_value)) .unchanged else .breaking;
            },
            // exhaustive: an object schema against a non-object schema is a breaking change.
            else => .breaking,
        },
        else => if (jsonValueEqual(old_value, new_value)) .unchanged else .breaking,
    };
}

fn isObjectSchemaStructuralKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "type") or
        std.mem.eql(u8, key, "properties") or
        std.mem.eql(u8, key, "required");
}

fn compareObjectSchema(
    old_obj: std.json.ObjectMap,
    new_obj: std.json.ObjectMap,
    direction: SchemaDirection,
) ApiResponseChange {
    // Any change to non-property keywords (e.g. additionalProperties,
    // minProperties, maxProperties) fails closed as breaking.
    {
        var it = old_obj.iterator();
        while (it.next()) |entry| {
            if (isObjectSchemaStructuralKey(entry.key_ptr.*)) continue;
            const other = new_obj.get(entry.key_ptr.*) orelse return .breaking;
            if (!jsonValueEqual(entry.value_ptr.*, other)) return .breaking;
        }
    }
    {
        var it = new_obj.iterator();
        while (it.next()) |entry| {
            if (isObjectSchemaStructuralKey(entry.key_ptr.*)) continue;
            if (old_obj.get(entry.key_ptr.*) == null) return .breaking;
        }
    }

    const old_props = getSchemaObject(old_obj, "properties");
    const new_props = getSchemaObject(new_obj, "properties");
    const old_required = getRequiredSet(old_obj);
    const new_required = getRequiredSet(new_obj);

    var has_addition = false;
    if (old_props) |old_map| {
        var it = old_map.iterator();
        while (it.next()) |entry| {
            const new_value = if (new_props) |new_map| new_map.get(entry.key_ptr.*) else null;
            if (new_value == null) return .breaking;
            const old_req = requiredContains(old_required, entry.key_ptr.*);
            const new_req = requiredContains(new_required, entry.key_ptr.*);
            if (old_req != new_req) {
                if (direction == .request and old_req and !new_req) {
                    has_addition = true;
                } else {
                    return .breaking;
                }
            }
            const prop_change = compareSchemaValue(entry.value_ptr.*, new_value.?, direction);
            if (prop_change == .breaking) return .breaking;
            if (prop_change == .dynamic) return .dynamic;
            if (prop_change == .additive) has_addition = true;
        }
    }

    if (new_props) |new_map| {
        var it = new_map.iterator();
        while (it.next()) |entry| {
            if (old_props == null or old_props.?.get(entry.key_ptr.*) == null) {
                // Adding a newly required field to a request schema breaks
                // callers that omit it.
                if (direction == .request and requiredContains(new_required, entry.key_ptr.*)) {
                    return .breaking;
                }
                has_addition = true;
            }
        }
    }

    // Check required entries not covered by `old_props`, including keys named
    // in `required` without a matching `properties` entry.
    if (new_required) |items| {
        for (items) |item| {
            switch (item) {
                .string => |key| {
                    if (requiredContains(old_required, key)) continue;
                    if (direction == .request) return .breaking;
                    if (new_props == null or new_props.?.get(key) == null) return .breaking;
                },
                .null, .bool, .integer, .float, .number_string, .array, .object => return .breaking,
            }
        }
    }
    if (old_required) |items| {
        for (items) |item| {
            switch (item) {
                .string => |key| {
                    if (requiredContains(new_required, key)) continue;
                    if (direction == .response) return .breaking;
                    has_addition = true;
                },
                .null, .bool, .integer, .float, .number_string, .array, .object => return .breaking,
            }
        }
    }

    return if (has_addition) .additive else .unchanged;
}

fn getSchemaObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    if (obj.get(key)) |value| {
        return switch (value) {
            .object => |map| map,
            // exhaustive: a value of another JSON kind reads as absent. compareObjectSchema reads only properties
            //     and required.
            else => null,
        };
    }
    return null;
}

fn getSchemaString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |value| {
        return switch (value) {
            .string => |str| str,
            // exhaustive: a value of another JSON kind reads as absent.
            else => null,
        };
    }
    return null;
}

fn getRequiredSet(obj: std.json.ObjectMap) ?[]const std.json.Value {
    if (obj.get("required")) |value| {
        return switch (value) {
            .array => |arr| arr.items,
            // exhaustive: a value of another JSON kind reads as absent.
            else => null,
        };
    }
    return null;
}

fn requiredContains(required: ?[]const std.json.Value, needle: []const u8) bool {
    const items = required orelse return false;
    for (items) |item| {
        switch (item) {
            .string => |value| if (std.mem.eql(u8, value, needle)) return true,
            // exhaustive: a required entry that is not a string names no property.
            else => {},
        }
    }
    return false;
}

fn jsonValueEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => switch (b) {
            .null => true,
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .bool => |av| switch (b) {
            .bool => |bv| av == bv,
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .integer => |av| switch (b) {
            .integer => |bv| av == bv,
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .float => |av| switch (b) {
            .float => |bv| av == bv,
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .string => |av| switch (b) {
            .string => |bv| std.mem.eql(u8, av, bv),
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .array => |av| switch (b) {
            .array => |bv| blk: {
                if (av.items.len != bv.items.len) break :blk false;
                for (av.items, bv.items) |lhs, rhs| {
                    if (!jsonValueEqual(lhs, rhs)) break :blk false;
                }
                break :blk true;
            },
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        .object => |av| switch (b) {
            .object => |bv| blk: {
                if (av.count() != bv.count()) break :blk false;
                var it = av.iterator();
                while (it.next()) |entry| {
                    const other = bv.get(entry.key_ptr.*) orelse break :blk false;
                    if (!jsonValueEqual(entry.value_ptr.*, other)) break :blk false;
                }
                break :blk true;
            },
            // exhaustive: values of different JSON kinds are not equal, and unequal reads as breaking.
            else => false,
        },
        // exhaustive: any other JSON kind is not equal, and unequal reads as breaking.
        else => false,
    };
}
