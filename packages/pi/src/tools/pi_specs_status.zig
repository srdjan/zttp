//! pi_specs_status - return the active spec set for a handler plus the
//! current discharge state of each active spec. The agent reads this
//! before drafting an edit so its repair plan targets the obligations the
//! compiler is enforcing.
//!
//! The tool runs the `zts check --json` analysis in-process to keep the implementation
//! a single source of truth with the in-process verifier; the JSON output
//! already includes `declared_specs` and `spec_diagnostics`.
//!
//! Input:
//!   { "path": "handler.ts" }
//!
//! Output:
//!   { "ok": bool,
//!     "declared_specs": ["idempotent", ...],
//!     "spec_diagnostics": [
//!       { "code": "ZTS500",
//!         "kind": "not_discharged",
//!         "spec_name": "idempotent",
//!         "suggestion": "remove Date.now() ..." } ] }

const std = @import("std");
const zts = @import("zts");
const registry_mod = @import("../registry/registry.zig");
const common = @import("common.zig");

const name = "pi_specs_status";

pub const tool: registry_mod.ToolDef = .{
    .name = name,
    .label = "specs-status",
    .effect = .execute_process,
    .context_policy = .exact,
    .model_exposure = .local_only,
    .description =
    \\Read the handler's active spec set and return each active spec's
    \\current discharge state. A source `Proof<T, P>` narrows
    \\the set; without one, all supported specs except the opt-in
    \\`authenticated` are active. Use this
    \\before drafting a repair plan: the discharge state plus the
    \\per-spec suggestion is the agent's authoritative target list, not
    \\the `--goal` CLI flag.
    \\
    \\Output kinds:
    \\  - "not_discharged"          (ZTS500 - corresponding HandlerProperties
    \\                               field is false; use the suggestion)
    \\  - "incompatible_with_import" (ZTS501 - spec contradicts an imported
    \\                               module; resolve the import or drop the
    \\                               spec, do not enter repair)
    \\  - "unknown_name"            (ZTS502 - spec name not in the v1 set;
    \\                               correct the typo)
    ,
    .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    .decode_json = decodeJson,
    .execute = execute,
};

fn decodeJson(
    allocator: std.mem.Allocator,
    args_json: []const u8,
) ![]const []const u8 {
    return registry_mod.helpers.decodeSingleStringField(allocator, args_json, "path");
}

fn execute(
    allocator: std.mem.Allocator,
    args: []const []const u8,
) anyerror!registry_mod.ToolResult {
    if (args.len == 0) {
        return registry_mod.ToolResult.err(allocator, name ++ ": requires a path\n");
    }

    const root = try common.workspaceRoot(allocator);
    defer allocator.free(root);
    const absolute = try common.resolveInsideWorkspace(allocator, root, args[0]);
    defer allocator.free(absolute);
    const relative = common.relativeToRoot(root, absolute);

    const argv = [_][]const u8{ "zts", "check", relative, "--json" };
    var outcome = try common.checkJsonOutcome(allocator, absolute, relative);
    defer outcome.deinit(allocator);

    // Parse the JSON and project just the spec section so the agent does
    // not have to parse the whole proof envelope on every invocation.
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, outcome.stdout, .{}) catch |err| {
        if (outcome.exit_code != 0) {
            return try common.commandOutcomeToToolResult(allocator, &argv, &outcome);
        }
        return registry_mod.ToolResult.errFmt(
            allocator,
            name ++ ": failed to parse zts check output: {s}\n",
            .{@errorName(err)},
        );
    };
    defer parsed.deinit();

    var out = registry_mod.helpers.TextBuffer.init(allocator);
    defer out.deinit();
    var w = out.writer();

    try w.writeAll("{\"ok\":");
    try w.writeAll(if (outcome.exit_code == 0) "true" else "false");

    const proof = blk: {
        if (parsed.value != .object) break :blk null;
        const proof_value = parsed.value.object.get("proof") orelse break :blk null;
        if (proof_value != .object) break :blk null;
        break :blk proof_value.object;
    };

    try w.writeAll(",\"declared_specs\":");
    if (proof) |p| {
        if (p.get("declared_specs")) |declared_value| {
            try writeJsonValue(w, declared_value);
        } else {
            try w.writeAll("[]");
        }
    } else {
        try w.writeAll("[]");
    }

    try w.writeAll(",\"spec_diagnostics\":");
    if (proof) |p| {
        if (p.get("spec_diagnostics")) |diag_value| {
            try writeJsonValue(w, diag_value);
        } else {
            try w.writeAll("[]");
        }
    } else {
        try w.writeAll("[]");
    }

    // A ZTS000 driver diagnostic (an unreadable file, a `requiredProperties`
    // refusal) is not a spec diagnostic. Show it, or `"ok":false` has no reason.
    var first_driver = true;
    if (parsed.value == .object) if (parsed.value.object.get("diagnostics")) |list| if (list == .array) {
        for (list.array.items) |item| {
            if (item != .object) continue;
            const code = item.object.get("code") orelse continue;
            if (code != .string or !std.mem.eql(u8, code.string, "ZTS000")) continue;
            try w.writeAll(if (first_driver) ",\"diagnostics\":[" else ",");
            first_driver = false;
            try writeJsonValue(w, item);
        }
    };
    if (!first_driver) try w.writeByte(']');

    try w.writeAll("}\n");

    const text = try out.toOwnedSlice();
    defer allocator.free(text);
    return try registry_mod.ToolResult.withPlainText(allocator, outcome.exit_code == 0, text);
}

fn writeJsonValue(w: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try zts.writeJsonString(w, s),
        .array => |arr| {
            try w.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try writeJsonValue(w, item);
            }
            try w.writeByte(']');
        },
        .object => |obj| {
            try w.writeByte('{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try w.writeByte(',');
                first = false;
                try zts.writeJsonString(w, entry.key_ptr.*);
                try w.writeByte(':');
                try writeJsonValue(w, entry.value_ptr.*);
            }
            try w.writeByte('}');
        },
    }
}

const testing = std.testing;

test "tool registers expected name and label" {
    try testing.expectEqualStrings("pi_specs_status", tool.name);
    try testing.expectEqualStrings("specs-status", tool.label);
    try testing.expect(std.mem.find(u8, tool.description, "Proof<T, P>") != null);
    try testing.expect(std.mem.find(u8, tool.description, "ZTS500") != null);
}

const IsolatedTmp = @import("../test_support/tmp.zig").IsolatedTmp;
const cwd_support = @import("../test_support/cwd.zig");

test "pi_specs_status runs in a workspace that has no build.zig" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "specs-status-inproc");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, "handler.ts",
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  return Response.json({ ok: true });
        \\}
        \\
    );

    const saved_cwd = try cwd_support.cwdPathAlloc(allocator);
    defer allocator.free(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);
    defer std.Io.Threaded.chdir(saved_cwd) catch {};

    var result = try execute(allocator, &.{"handler.ts"});
    defer result.deinit(allocator);
    try testing.expect(result.ok);
    try testing.expect(std.mem.find(u8, result.llm_text, "\"declared_specs\":[\"deterministic\"]") != null);
}

test "pi_specs_status shows the requiredProperties refusal" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "specs-status-required");
    defer tmp.cleanup(allocator);
    try required_project.write(allocator, &tmp);

    const saved_cwd = try cwd_support.cwdPathAlloc(allocator);
    defer allocator.free(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);
    defer std.Io.Threaded.chdir(saved_cwd) catch {};

    var result = try execute(allocator, &.{"src/handler.ts"});
    defer result.deinit(allocator);
    try testing.expect(!result.ok);
    try testing.expect(std.mem.startsWith(u8, result.llm_text, "{\"ok\":false,\"declared_specs\":[\"cost_bounded\"],\"spec_diagnostics\":[],\"diagnostics\":[{\"code\":\"ZTS000\""));
    try testing.expect(std.mem.find(u8, result.llm_text, required_project.refusal) != null);
}

test "pi_specs_status output is unchanged when the project has no requiredProperties" {
    const allocator = testing.allocator;
    var tmp = try IsolatedTmp.init(allocator, "specs-status-plain");
    defer tmp.cleanup(allocator);
    try tmp.writeFile(allocator, "handler.ts",
        \\function handler(req: Request): Proof<Response, "deterministic"> {
        \\  return Response.json({ ok: true });
        \\}
        \\
    );

    const saved_cwd = try cwd_support.cwdPathAlloc(allocator);
    defer allocator.free(saved_cwd);
    try std.Io.Threaded.chdir(tmp.abs_path);
    defer std.Io.Threaded.chdir(saved_cwd) catch {};

    var result = try execute(allocator, &.{"handler.ts"});
    defer result.deinit(allocator);
    try testing.expect(result.ok);
    try testing.expectEqualStrings("{\"ok\":true,\"declared_specs\":[\"deterministic\"],\"spec_diagnostics\":[]}\n", result.llm_text);
}

const required_project = @import("../test_support/required_properties_project.zig");
