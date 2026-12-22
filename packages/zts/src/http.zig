//! HTTP Request/Response and JSX runtime for zttp integration
//!
//! Native implementations of:
//! - Request class
//! - Response class with helpers (json, text, html, redirect)
//! - h() hyperscript function
//! - renderToString() for SSR

const std = @import("std");
const value = @import("value.zig");
const object = @import("object.zig");
const context = @import("context.zig");
const string = @import("string.zig");
const util = @import("modules/internal/util.zig");
const bytes_mod = @import("bytes.zig");
const dict_mod = @import("dict.zig");
const helpers = @import("builtins/helpers.zig");
const json_mod = @import("modules/data/json_mod.zig");
const statusTextFor = @import("zts-base").status_text.forCode;
const json_utils = @import("zts-base").json_utils;
const header_names = @import("zts-base").header_names;

// ============================================================================
// Function Component Callback
// ============================================================================

/// Callback for calling JS function components during SSR and from the array
/// higher-order functions. Declared on the Context (see
/// `context.CallFunctionFn`) rather than in thread-local state: a nested
/// dispatch runs on its own Context, so it cannot clear the caller's callback.
pub const CallFunctionFn = context.CallFunctionFn;

/// Install the callback for this Context (called by the runtime at bind time).
pub fn setCallFunctionCallback(ctx: *context.Context, callback: CallFunctionFn) void {
    ctx.call_function_callback = callback;
}

/// Clear the callback for this Context.
pub fn clearCallFunctionCallback(ctx: *context.Context) void {
    ctx.call_function_callback = null;
}

// ============================================================================
// Request Object
// ============================================================================

/// The body readers spec 7.2 names. They are globals rather than module
/// exports because a request is a global the runtime hands the handler, and
/// because minting the `Bytes` `requestBody` returns needs
/// `Context.createBytes`, which the SDK cannot reach - the same reason
/// `zttp:bytes` lives in the engine tier.
///
/// `BodyError` is the one type in section 7.2 the spec names and never
/// defines. Two members, chosen here and recorded rather than assumed:
/// `absent`, because the runtime writes `undefined` for a request that
/// carries no body, and `invalid-encoding`, reusing the shape and field names
/// `zttp:bytes` already uses for the same failure - a body arrives as octets
/// and nothing upstream validates that they are UTF-8.
const BODY_ABSENT = "absent";
const BODY_INVALID_ENCODING = "invalid-encoding";

/// The body string of a request, or null when it carries none. `undefined` is
/// what the runtime writes for an absent body, so that is the one reading; a
/// non-string body is treated the same way rather than coerced.
fn requestBodyText(ctx: *context.Context, args: []const value.JSValue) ?[]const u8 {
    if (args.len == 0 or !args[0].isObject()) return null;
    const req = object.JSObject.fromValue(args[0]);
    const pool = ctx.hidden_class_pool orelse return null;
    const body_val = req.getProperty(pool, object.Atom.body) orelse return null;
    if (body_val.isUndefined() or body_val.isNull()) return null;
    return helpers.getStringDataCtx(body_val, ctx);
}

/// `{ kind, ... }` wrapped as the error arm of a `Result`.
fn bodyFailure(ctx: *context.Context, kind: []const u8, offset: ?usize) value.JSValue {
    const pool = ctx.hidden_class_pool orelse return helpers.createResultErr(ctx, value.JSValue.undefined_val);
    const obj = ctx.createObject(null) catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);

    const kind_atom = ctx.atoms.intern("kind") catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);
    const kind_text = ctx.createString(kind) catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);
    obj.setProperty(ctx.allocator, pool, kind_atom, kind_text) catch {};

    if (offset) |at| {
        const enc_atom = ctx.atoms.intern("encoding") catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);
        const enc_text = ctx.createString("utf-8") catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);
        obj.setProperty(ctx.allocator, pool, enc_atom, enc_text) catch {};
        const off_atom = ctx.atoms.intern("offset") catch return helpers.createResultErr(ctx, value.JSValue.undefined_val);
        obj.setProperty(ctx.allocator, pool, off_atom, value.JSValue.fromInt(@intCast(at))) catch {};
    }
    return helpers.createResultErr(ctx, value.JSValue.fromPtr(obj));
}

/// `requestBody(request): Bytes` - total. An absent body and an empty body are
/// both zero octets, so there is nothing for this to fail on; the distinction
/// between them is what `requestText` reports.
pub fn requestBody(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);
    const text = requestBodyText(ctx, args) orelse "";
    const out = try bytes_mod.fromSlice(ctx, text);
    return value.JSValue.fromPtr(out);
}

/// `requestText(request): Result<string, BodyError>`.
pub fn requestText(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);
    const text = requestBodyText(ctx, args) orelse return bodyFailure(ctx, BODY_ABSENT, null);
    if (bytes_mod.firstInvalidUtf8(text)) |offset| {
        return bodyFailure(ctx, BODY_INVALID_ENCODING, offset);
    }
    return helpers.createResultOk(ctx, try ctx.createString(text));
}

/// `requestJson(request): Result<JsonValue, JsonError | BodyError>` - the body
/// rules first, then spec 6.4's JSON rules, unchanged and shared with
/// `parseJson` rather than restated.
pub fn requestJson(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);
    const text = requestBodyText(ctx, args) orelse return bodyFailure(ctx, BODY_ABSENT, null);
    if (bytes_mod.firstInvalidUtf8(text)) |offset| {
        return bodyFailure(ctx, BODY_INVALID_ENCODING, offset);
    }
    return json_mod.parseTextForAbi(ctx, text);
}

// ============================================================================
// Response Object
// ============================================================================

/// Create a basic Response object
pub fn createResponse(
    ctx: *context.Context,
    body: []const u8,
    status: u16,
    content_type: []const u8,
) !value.JSValue {
    const body_str = try ctx.createStringPtr(body);
    return createResponseFromString(ctx, body_str, status, content_type);
}

/// Create a Response object using an existing JSString body (avoids extra copy).
pub fn createResponseFromString(
    ctx: *context.Context,
    body_str: *string.JSString,
    status: u16,
    content_type: []const u8,
) !value.JSValue {
    if (ctx.http.shapes) |shapes| {
        const resp_obj = try ctx.createObjectWithClass(shapes.response.class_idx, null);

        resp_obj.setSlot(shapes.response.body_slot, value.JSValue.fromPtr(body_str));
        resp_obj.setSlot(shapes.response.status_slot, value.JSValue.fromInt(@intCast(status)));

        const status_text_val: value.JSValue = if (ctx.getCachedStatusText(status)) |cached| value.JSValue.fromPtr(cached) else try ctx.createString(statusTextFor(status));
        resp_obj.setSlot(shapes.response.status_text_slot, status_text_val);

        resp_obj.setSlot(shapes.response.ok_slot, value.JSValue.fromBool(status >= 200 and status < 300));

        const headers_obj = try ctx.createObjectWithClass(shapes.response_headers.class_idx, null);
        const ct_val: value.JSValue = if (ctx.getCachedContentType(content_type)) |cached| value.JSValue.fromPtr(cached) else try ctx.createString(content_type);
        headers_obj.setSlot(shapes.response_headers.content_type_slot, ct_val);
        resp_obj.setSlot(shapes.response.headers_slot, headers_obj.toValue());

        return resp_obj.toValue();
    }

    const resp_obj = try ctx.createObject(null);

    // Set body using existing JSString
    try ctx.setPropertyChecked(resp_obj, object.Atom.body, value.JSValue.fromPtr(body_str));

    // Set status (using predefined atom)
    try ctx.setPropertyChecked(resp_obj, object.Atom.status, value.JSValue.fromInt(@intCast(status)));

    // Set statusText
    const status_text_atom = if (ctx.http.strings) |cache| cache.status_text_atom else try ctx.atoms.intern("statusText");
    const status_text_val: value.JSValue = if (ctx.getCachedStatusText(status)) |cached| value.JSValue.fromPtr(cached) else try ctx.createString(statusTextFor(status));
    try ctx.setPropertyChecked(resp_obj, status_text_atom, status_text_val);

    // Set ok (status 200-299)
    const ok_atom = object.Atom.ok;
    try ctx.setPropertyChecked(resp_obj, ok_atom, value.JSValue.fromBool(status >= 200 and status < 300));

    // Set headers (using predefined atom)
    const headers_obj = try ctx.createObject(null);
    const ct_atom = if (ctx.http.strings) |cache| cache.content_type_atom else try ctx.atoms.intern("Content-Type");
    const ct_val: value.JSValue = if (ctx.getCachedContentType(content_type)) |cached| value.JSValue.fromPtr(cached) else try ctx.createString(content_type);
    try ctx.setPropertyChecked(headers_obj, ct_atom, ct_val);
    try ctx.setPropertyChecked(resp_obj, object.Atom.headers, headers_obj.toValue());

    return resp_obj.toValue();
}

/// Copy each own enumerable string member of `args[1].headers` into the headers
/// object of `response`, after the content type. A reserved name, a name that is
/// not an HTTP token, a value with CR, LF, or NUL, and a non-string value throw,
/// so the request answers 500. The type checker refuses these in source; a typed
/// value that width subtyping widened can still carry one (P8 finding 4).
fn withInitHeaders(ctx: *context.Context, response: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    if (args.len < 2 or !args[1].isObject()) return response;
    const pool = ctx.hidden_class_pool orelse return response;
    const init = object.JSObject.fromValue(args[1]);
    const headers_atom = try ctx.atoms.intern("headers");
    const init_headers = init.getProperty(pool, headers_atom) orelse return response;
    if (!init_headers.isObject()) return response;
    const source = object.JSObject.fromValue(init_headers);
    const response_obj = object.JSObject.fromValue(response);
    const target_val = response_obj.getProperty(pool, object.Atom.headers) orelse return response;
    const target = object.JSObject.fromValue(target_val);

    const ra = ctx.requestAllocator();
    const keys = try source.getOwnEnumerableKeys(ra, pool);
    defer ra.free(keys);
    for (keys) |key| {
        const name = util.atomToString(key, &ctx.atoms) orelse continue;
        const member = source.getOwnProperty(pool, key) orelse continue;
        if (member.isUndefined() or member.isNull()) continue;
        const text = helpers.getStringDataCtx(member, ctx) orelse
            return util.throwError(ctx, "TypeError", "Response headers must be object<string,string>");
        if (header_names.isReserved(name))
            return util.throwError(ctx, "TypeError", "Response header name is reserved for the server");
        if (!header_names.isValidPair(name, text))
            return util.throwError(ctx, "TypeError", "Response header is not a valid HTTP header");
        try ctx.setPropertyChecked(target, try ctx.atoms.intern(name), try ctx.createString(text));
    }
    return response;
}

fn normalizeStatus(default_status: u16, status_val: value.JSValue) u16 {
    if (!status_val.isInt()) return default_status;
    const raw = status_val.getInt();
    if (raw < 100 or raw > 599) return 500;
    return @intCast(raw);
}

fn statusFromInitObject(ctx: *context.Context, init: *object.JSObject, default_status: u16) u16 {
    const pool = ctx.hidden_class_pool orelse return default_status;
    const status_atom = ctx.atoms.intern("status") catch return default_status;
    if (init.getProperty(pool, status_atom)) |status_val| {
        return normalizeStatus(default_status, status_val);
    }
    return default_status;
}

/// Response.json(data) - Create JSON response
pub fn responseJson(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return createResponse(ctx, "{}", 200, "application/json");
    }

    // Serialize the data to JSON
    const data = args[0];
    const json_js = try valueToJsonString(ctx, data);

    var status: u16 = 200;
    if (args.len > 1 and args[1].isObject()) {
        const init = object.JSObject.fromValue(args[1]);
        status = statusFromInitObject(ctx, init, status);
    }

    return withInitHeaders(ctx, try createResponseFromString(ctx, json_js, status, "application/json"), args);
}

/// Response.rawJson(jsonString) - Create JSON response from pre-serialized string
/// Bypasses object serialization for maximum performance when JSON is already built.
pub fn responseRawJson(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return createResponse(ctx, "{}", 200, "application/json");
    }

    // Get the pre-serialized JSON string
    const json_str = try getStringArgWithCtx(args[0], ctx);

    var status: u16 = 200;
    if (args.len > 1 and args[1].isObject()) {
        const init = object.JSObject.fromValue(args[1]);
        status = statusFromInitObject(ctx, init, status);
    }

    return withInitHeaders(ctx, try createResponse(ctx, json_str, status, "application/json"), args);
}

/// Response.text(text) - Create text response
pub fn responseText(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return createResponse(ctx, "", 200, "text/plain; charset=utf-8");
    }

    const text = try getStringArgWithCtx(args[0], ctx);
    var status: u16 = 200;
    if (args.len > 1 and args[1].isObject()) {
        const init = object.JSObject.fromValue(args[1]);
        status = statusFromInitObject(ctx, init, status);
    }

    return withInitHeaders(ctx, try createResponse(ctx, text, status, "text/plain; charset=utf-8"), args);
}

/// Response.html(html) - Create HTML response
pub fn responseHtml(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return createResponse(ctx, "", 200, "text/html; charset=utf-8");
    }

    const html = try getStringArgWithCtx(args[0], ctx);
    var status: u16 = 200;
    if (args.len > 1 and args[1].isObject()) {
        const init = object.JSObject.fromValue(args[1]);
        status = statusFromInitObject(ctx, init, status);
    }

    return withInitHeaders(ctx, try createResponse(ctx, html, status, "text/html; charset=utf-8"), args);
}

/// Response.redirect(url, status?) - Create redirect response
pub fn responseRedirect(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return value.JSValue.undefined_val;
    }

    const url = try getStringArgWithCtx(args[0], ctx);
    var status: u16 = 302;
    if (args.len > 1 and args[1].isInt()) {
        status = normalizeStatus(status, args[1]);
    }

    // Create response with Location header
    const resp_obj = try ctx.createObject(null);

    const body_atom = try ctx.atoms.intern("_body");
    const body_str = try ctx.createString("");
    try ctx.setPropertyChecked(resp_obj, body_atom, body_str);

    const status_atom = try ctx.atoms.intern("status");
    try ctx.setPropertyChecked(resp_obj, status_atom, value.JSValue.fromInt(@intCast(status)));

    const headers_atom = try ctx.atoms.intern("headers");
    const headers_obj = try ctx.createObject(null);
    const location_atom = try ctx.atoms.intern("Location");
    const location_str = try ctx.createString(url);
    try ctx.setPropertyChecked(headers_obj, location_atom, location_str);
    try ctx.setPropertyChecked(resp_obj, headers_atom, headers_obj.toValue());

    return resp_obj.toValue();
}

/// new Response(body, init) - Response constructor (Web API compatible)
pub fn responseConstructor(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    // Default to empty text response
    var body: []const u8 = "";
    var status: u16 = 200;
    var content_type: []const u8 = "text/plain; charset=utf-8";

    // Get body from first argument
    if (args.len > 0 and args[0].isAnyString()) {
        body = try getStringArgWithCtx(args[0], ctx);
    }

    // Get init options from second argument
    if (args.len > 1 and args[1].isObject()) {
        const init = object.JSObject.fromValue(args[1]);
        const pool = ctx.hidden_class_pool orelse return createResponse(ctx, body, status, content_type);

        // Get status
        status = statusFromInitObject(ctx, init, status);

        // Get headers for content-type
        const headers_atom = ctx.atoms.intern("headers") catch return createResponse(ctx, body, status, content_type);
        if (init.getProperty(pool, headers_atom)) |hdr| {
            if (hdr.isObject()) {
                const headers_obj = object.JSObject.fromValue(hdr);
                const ct_atom = ctx.atoms.intern("Content-Type") catch return createResponse(ctx, body, status, content_type);
                if (headers_obj.getProperty(pool, ct_atom)) |ct| {
                    if (ct.isAnyString()) {
                        content_type = try getStringArgWithCtx(ct, ctx);
                    }
                }
            }
        }
    }

    return createResponse(ctx, body, status, content_type);
}

// ============================================================================
// JSX Runtime
// ============================================================================

fn appendChild(
    ctx: *context.Context,
    children_arr: *object.JSObject,
    child_count: *u32,
    child: value.JSValue,
    depth: u32,
) !void {
    if (depth >= RENDER_MAX_DEPTH) return error.RenderDepthExceeded;
    if (child.isNull() or child.isUndefined()) return;

    if (child.isObject()) {
        const obj = object.JSObject.fromValue(child);
        if (obj.class_id == .array) {
            const len = obj.getArrayLength();
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                if (obj.getIndex(i)) |nested| {
                    try appendChild(ctx, children_arr, child_count, nested, depth + 1);
                }
            }
            return;
        }
    }

    try ctx.setIndexChecked(children_arr, child_count.*, child);
    child_count.* += 1;
}

/// h(tag, props, ...children) - Create virtual DOM node
pub fn h(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    // Tag (first arg), defaults to "div"
    const tag_val = if (args.len > 0) args[0] else blk: {
        break :blk try ctx.createString("div");
    };

    // Props (second arg) - pass null through instead of allocating empty object
    const props_val = if (args.len > 1 and args[1].isObject())
        args[1]
    else
        value.JSValue.null_val;

    // Collect children (remaining args)
    const children_arr = try ctx.createArray();
    children_arr.prototype = ctx.array_prototype;
    var child_count: u32 = 0;
    if (args.len > 2) {
        for (args[2..]) |child| {
            try appendChild(ctx, children_arr, &child_count, child, 0);
        }
    }
    children_arr.setArrayLength(child_count);

    // Create vnode with preallocated shape for direct slot writes
    if (ctx.http.vnode) |shape| {
        const node = try ctx.createObjectWithClass(shape.class_idx, null);
        node.setSlot(shape.tag_slot, tag_val);
        node.setSlot(shape.props_slot, props_val);
        node.setSlot(shape.children_slot, children_arr.toValue());
        return node.toValue();
    }

    // Fallback: dynamic property setting
    const node = try ctx.createObject(null);
    try ctx.setPropertyChecked(node, .tag, tag_val);
    try ctx.setPropertyChecked(node, .props, props_val);
    try ctx.setPropertyChecked(node, .children, children_arr.toValue());
    return node.toValue();
}

/// renderToString(node) - Render virtual DOM to HTML string
pub fn renderToString(ctx_ptr: *anyopaque, _: value.JSValue, args: []const value.JSValue) anyerror!value.JSValue {
    const ctx = util.castContext(ctx_ptr);

    if (args.len == 0) {
        return ctx.createString("") catch return value.JSValue.undefined_val;
    }

    // Reentrant calls (e.g. a function component calling renderToString) must not
    // clear or overwrite the outer call's shared buffer.
    if (ctx.render_in_use) {
        var local_aw: std.Io.Writer.Allocating = .init(ctx.scratchAllocator());
        defer local_aw.deinit();
        try renderNode(ctx, args[0], &local_aw.writer, 0);
        return try ctx.createString(local_aw.written());
    }

    ctx.render_in_use = true;
    defer ctx.render_in_use = false;

    const aw = &ctx.render_writer;
    defer resetSerializationWriter(aw);
    try renderNode(ctx, args[0], &aw.writer, 0);
    return try ctx.createString(aw.written());
}

const RenderError = std.Io.Writer.Error || error{ OutOfMemory, ArenaObjectEscape, NoHiddenClassPool, JsonDepthExceeded, RenderDepthExceeded, ComponentFailed, RequestTimeout, NonStringDictKey };

/// Nesting bound for renderNode, renderRawChildren, and appendChild; matches JSON_MAX_DEPTH.
const RENDER_MAX_DEPTH: u32 = 512;

/// Render a single node to the writer
fn renderNode(ctx: *context.Context, node: value.JSValue, writer: *std.Io.Writer, depth: u32) RenderError!void {
    if (depth >= RENDER_MAX_DEPTH) return error.RenderDepthExceeded;

    // Handle null/undefined
    if (node.isNull() or node.isUndefined()) return;

    // Handle string-like values (flat, slice)
    if (node.isAnyString()) {
        const text = try getStringArgWithCtx(node, ctx);
        try escapeHtml(text, writer);
        return;
    }

    // Handle number
    if (node.isInt()) {
        try writer.print("{d}", .{node.getInt()});
        return;
    }
    if (node.isFloat64()) {
        var buf: [345]u8 = undefined;
        try writer.writeAll(string.formatFloatToBuf(&buf, node.getFloat64()));
        return;
    }

    // Handle boolean (don't render)
    if (node.isBool()) return;

    // Handle object (virtual DOM node or array)
    if (node.isObject()) {
        const obj = object.JSObject.fromValue(node);

        // Check if it's an array (nested children from {props.children})
        if (obj.class_id == .array) {
            const len = obj.getArrayLength();
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                if (obj.getIndex(i)) |child| {
                    try renderNode(ctx, child, writer, depth + 1);
                }
            }
            return;
        }

        const pool = ctx.hidden_class_pool orelse return error.NoHiddenClassPool;

        // Check for tag property (vnode)
        const tag_val = obj.getProperty(pool, .tag) orelse return;

        // Handle function components (tag is a callable function)
        if (tag_val.isCallable()) {
            const call_fn = ctx.call_function_callback orelse return;

            // Get props (or create empty object if not present but children exist)
            var props_val = obj.getProperty(pool, .props) orelse value.JSValue.null_val;
            const children_val = obj.getProperty(pool, .children);

            // Add children to props if present
            if (children_val) |cv| {
                if (props_val.isObject()) {
                    // Add children to existing props
                    const props_obj = object.JSObject.fromValue(props_val);
                    try ctx.setPropertyChecked(props_obj, .children, cv);
                } else {
                    // Create new props object with children
                    const new_props = try ctx.createObject(null);
                    try ctx.setPropertyChecked(new_props, .children, cv);
                    props_val = new_props.toValue();
                }
            }

            // Call the component function with props
            const func_obj = object.JSObject.fromValue(tag_val);
            const call_args = [_]value.JSValue{props_val};
            const component_result = call_fn(ctx, func_obj, &call_args) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.RequestTimeout => return error.RequestTimeout,
                else => return error.ComponentFailed,
            };

            // Recursively render the result
            try renderNode(ctx, component_result, writer, depth + 1);
            return;
        }

        // Fragment: null tag means render children without wrapper
        if (tag_val.isNull()) {
            if (obj.getProperty(pool, .children)) |children| {
                try renderChildren(ctx, children, writer, depth + 1);
            }
            return;
        }

        // HTML element
        if (tag_val.isAnyString()) {
            const tag_data = try getStringArgWithCtx(tag_val, ctx);
            try writer.writeByte('<');
            try writer.writeAll(tag_data);

            // Render attributes from props
            if (obj.getProperty(pool, .props)) |props_val| {
                if (props_val.isObject()) {
                    try renderAttributes(ctx, props_val, writer);
                }
            }

            // Check for void elements
            if (isVoidElement(tag_data)) {
                try writer.writeAll(" />");
                return;
            }

            try writer.writeByte('>');

            // Render children - use raw output for style/script elements
            if (obj.getProperty(pool, .children)) |children| {
                if (isRawTextElement(tag_data)) {
                    try renderRawChildren(ctx, children, writer, depth + 1);
                } else {
                    try renderChildren(ctx, children, writer, depth + 1);
                }
            }

            try writer.writeAll("</");
            try writer.writeAll(tag_data);
            try writer.writeByte('>');
        }
    }
}

/// Render children value - delegates to renderNode which handles all types.
fn renderChildren(ctx: *context.Context, children: value.JSValue, writer: *std.Io.Writer, depth: u32) RenderError!void {
    try renderNode(ctx, children, writer, depth);
}

/// Render HTML attributes from props object
fn renderAttributes(ctx: *context.Context, props: value.JSValue, writer: anytype) !void {
    if (!props.isObject()) return;

    const props_obj = object.JSObject.fromValue(props);

    // Get pool for property iteration
    const pool = ctx.hidden_class_pool orelse return;
    const class_idx = props_obj.hidden_class_idx;
    if (class_idx.isNone()) return;

    const idx = class_idx.toInt();
    if (idx >= pool.count) return;

    const prop_count = pool.property_counts.items[idx];
    if (prop_count == 0) return;

    const start = pool.properties_starts.items[idx];
    const names = pool.property_names.items[start..][0..prop_count];
    const offsets = pool.property_offsets.items[start..][0..prop_count];

    for (names, offsets) |prop_name, prop_offset| {
        // Skip reserved slots (used by native functions)
        const atom_int = @backingInt(prop_name);
        if (atom_int >= 0xFFFE) continue;

        // Get the property name string
        const name = ctx.atoms.getName(prop_name) orelse continue;

        // Skip internal properties (children) and event handlers (onClick, etc)
        if (std.mem.eql(u8, name, "children")) continue;
        if (name.len >= 2 and name[0] == 'o' and name[1] == 'n') continue;

        const val = props_obj.getSlot(prop_offset);
        if (val.isNull() or val.isUndefined()) continue;
        if (val.isFalse()) continue;

        try writer.writeByte(' ');

        // Handle className -> class
        if (std.mem.eql(u8, name, "className")) {
            try writer.writeAll("class");
        } else {
            try writer.writeAll(name);
        }

        if (!val.isTrue()) {
            try writer.writeAll("=\"");
            if (val.stringBytes()) |str_bytes| {
                try escapeAttr(str_bytes, writer);
            } else if (val.isInt()) {
                try writer.print("{d}", .{val.getInt()});
            } else if (val.isFloat64()) {
                var buf: [345]u8 = undefined;
                try writer.writeAll(string.formatFloatToBuf(&buf, val.getFloat64()));
            }
            try writer.writeByte('"');
        }
    }
}

/// Escape HTML special characters using scan-then-copy for bulk writes.
fn escapeHtml(text: []const u8, writer: *std.Io.Writer) RenderError!void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const replacement: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => continue,
        };
        if (i > start) try writer.writeAll(text[start..i]);
        try writer.writeAll(replacement);
        start = i + 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

/// Escape attribute value using scan-then-copy for bulk writes.
fn escapeAttr(text: []const u8, writer: anytype) !void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        const replacement: []const u8 = switch (c) {
            '&' => "&amp;",
            '"' => "&quot;",
            '\'' => "&#x27;",
            else => continue,
        };
        if (i > start) try writer.writeAll(text[start..i]);
        try writer.writeAll(replacement);
        start = i + 1;
    }
    if (start < text.len) try writer.writeAll(text[start..]);
}

/// Check if element is a void element (self-closing).
/// Uses first-char dispatch to avoid linear scan of all 14 void elements.
fn isVoidElement(tag: []const u8) bool {
    if (tag.len < 2) return false;
    return switch (tag[0]) {
        'a' => std.mem.eql(u8, tag, "area"),
        'b' => std.mem.eql(u8, tag, "base") or std.mem.eql(u8, tag, "br"),
        'c' => std.mem.eql(u8, tag, "col"),
        'e' => std.mem.eql(u8, tag, "embed"),
        'h' => std.mem.eql(u8, tag, "hr"),
        'i' => std.mem.eql(u8, tag, "img") or std.mem.eql(u8, tag, "input"),
        'l' => std.mem.eql(u8, tag, "link"),
        'm' => std.mem.eql(u8, tag, "meta"),
        'p' => std.mem.eql(u8, tag, "param"),
        's' => std.mem.eql(u8, tag, "source"),
        't' => std.mem.eql(u8, tag, "track"),
        'w' => std.mem.eql(u8, tag, "wbr"),
        else => false,
    };
}

/// Check if element should have raw (unescaped) text content
fn isRawTextElement(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "style") or std.mem.eql(u8, tag, "script");
}

/// Render children without HTML escaping (for style/script elements)
fn renderRawChildren(ctx: *context.Context, children: value.JSValue, writer: anytype, depth: u32) !void {
    if (depth >= RENDER_MAX_DEPTH) return error.RenderDepthExceeded;

    if (children.isNull() or children.isUndefined()) return;

    if (children.isAnyString()) {
        const text = try getStringArgWithCtx(children, ctx);
        try writer.writeAll(text);
        return;
    }

    if (children.isInt()) {
        try writer.print("{d}", .{children.getInt()});
        return;
    }
    if (children.isFloat64()) {
        var buf: [345]u8 = undefined;
        try writer.writeAll(string.formatFloatToBuf(&buf, children.getFloat64()));
        return;
    }

    // Handle array of children
    if (children.isObject()) {
        const children_obj = object.JSObject.fromValue(children);
        if (children_obj.class_id == .array) {
            const len = children_obj.getArrayLength();
            var i: u32 = 0;
            while (i < len) : (i += 1) {
                if (children_obj.getIndex(i)) |child| {
                    try renderRawChildren(ctx, child, writer, depth + 1);
                }
            }
        }
    }
}

// ============================================================================
// Helpers
// ============================================================================

fn getStringArgWithCtx(val: value.JSValue, ctx: ?*context.Context) ![]const u8 {
    _ = ctx;
    if (val.isString()) {
        return val.toPtr(string.JSString).data();
    }
    if (val.isStringSlice()) {
        return val.toPtr(string.SliceString).data();
    }
    return "";
}

/// Estimate JSON size for buffer pre-allocation
fn estimateJsonSize(val: value.JSValue) usize {
    if (val.isObject()) {
        const obj = object.JSObject.fromValue(val);
        if (obj.class_id == .array) {
            return 32 + obj.getArrayLength() * 16;
        }
        // Conservative estimate for objects (property count not directly accessible)
        return 256;
    }
    if (val.isString()) {
        const str = val.toPtr(string.JSString);
        return str.len + 2; // quotes
    }
    return 32;
}

/// Fast integer to string writing (avoids format string parsing overhead)
fn writeInt(writer: *std.Io.Writer, val: i32) RenderError!void {
    var n: u32 = if (val < 0)
        @intCast(-@as(i64, val))
    else
        @intCast(val);
    var buf: [12]u8 = undefined; // -2147483648 is 11 chars + null
    var i: usize = buf.len;

    const negative = val < 0;

    // Write digits in reverse
    if (n == 0) {
        i -= 1;
        buf[i] = '0';
    } else {
        while (n > 0) {
            i -= 1;
            buf[i] = @intCast((n % 10) + '0');
            n /= 10;
        }
    }

    if (negative) {
        i -= 1;
        buf[i] = '-';
    }

    try writer.writeAll(buf[i..]);
}

fn resetSerializationWriter(aw: *std.Io.Writer.Allocating) void {
    const retain_limit = 64 * 1024;
    if (aw.writer.buffer.len <= retain_limit) {
        aw.clearRetainingCapacity();
        return;
    }
    const allocator = aw.allocator;
    aw.deinit();
    aw.* = .init(allocator);
}

/// Convert a JSValue to a JS string using the reusable JSON buffer.
pub fn valueToJsonString(ctx: *context.Context, val: value.JSValue) !*string.JSString {
    const aw = &ctx.json_writer;
    defer resetSerializationWriter(aw);
    try aw.ensureTotalCapacity(estimateJsonSize(val));
    try writeJsonDepth(ctx, val, &aw.writer, 0);
    return try ctx.createStringPtr(aw.written());
}

const JSON_MAX_DEPTH: u32 = 512;

fn writeJsonDepth(ctx: *context.Context, val: value.JSValue, writer: *std.Io.Writer, depth: u32) RenderError!void {
    if (depth >= JSON_MAX_DEPTH) return error.JsonDepthExceeded;
    return writeJson(ctx, val, writer, depth);
}

fn writeJson(ctx: *context.Context, val: value.JSValue, writer: *std.Io.Writer, depth: u32) RenderError!void {
    if (val.isNull()) {
        try writer.writeAll("null");
    } else if (val.isUndefined()) {
        try writer.writeAll("null");
    } else if (val.isTrue()) {
        try writer.writeAll("true");
    } else if (val.isFalse()) {
        try writer.writeAll("false");
    } else if (val.isInt()) {
        try writeInt(writer, val.getInt());
    } else if (val.isFloat64()) {
        const f = val.getFloat64();
        // Handle special float values
        if (std.math.isNan(f) or std.math.isInf(f)) {
            try writer.writeAll("null");
        } else {
            try writer.print("{d}", .{f});
        }
    } else if (val.isAnyString()) {
        // Handle all string types: flat strings and slices
        const data = blk: {
            if (val.isString()) {
                break :blk val.toPtr(string.JSString).data();
            } else {
                // String slice
                const slice = val.toPtr(string.SliceString);
                break :blk slice.data();
            }
        };
        try json_utils.writeJsonString(writer, data);
    } else if (val.isObject()) {
        const obj = object.JSObject.fromValue(val);
        // A Dict keeps its entries in the object's own slots and carries no
        // hidden-class properties, so the property walk below saw an empty
        // object and served `{}` - every key and value dropped, with a 200 and
        // no diagnostic. `stringifyJson` in `modules/data/json_mod.zig` has
        // always handled the class; this is the second encoder, and it did
        // not. Spec 6.4 encodes a string-keyed Dict in insertion order.
        if (obj.class_id == .dict) {
            try writer.writeByte('{');
            const total = dict_mod.count(obj);
            var written: u32 = 0;
            var i: u32 = 0;
            while (i < total) : (i += 1) {
                const key = dict_mod.keyAt(obj, i);
                // A non-string key has no JSON spelling. Skipping it would be
                // the same silent loss this arm exists to end, so the whole
                // encode fails and the caller sees it.
                if (!key.isAnyString()) return RenderError.NonStringDictKey;
                if (written > 0) try writer.writeByte(',');
                written += 1;
                try writeJsonDepth(ctx, key, writer, depth + 1);
                try writer.writeByte(':');
                try writeJsonDepth(ctx, dict_mod.valueAt(obj, i), writer, depth + 1);
            }
            try writer.writeByte('}');
            return;
        }
        if (obj.class_id == .array) {
            try writer.writeByte('[');
            const len = obj.getArrayLength();
            for (0..len) |i| {
                if (i > 0) try writer.writeByte(',');
                // Use getIndex for array elements (stored in inline_slots[1..])
                if (obj.getIndex(@intCast(i))) |elem| {
                    try writeJsonDepth(ctx, elem, writer, depth + 1);
                } else {
                    try writer.writeAll("null");
                }
            }
            try writer.writeByte(']');
        } else {
            try writer.writeByte('{');
            var first = true;

            // Get properties from the pool using SoA layout
            const pool = ctx.hidden_class_pool orelse {
                try writer.writeByte('}');
                return;
            };
            const class_idx = obj.hidden_class_idx;
            if (!class_idx.isNone()) {
                const idx = class_idx.toInt();
                if (idx < pool.count) {
                    const prop_count = pool.property_counts.items[idx];
                    if (prop_count > 0) {
                        const start = pool.properties_starts.items[idx];
                        if (start + prop_count > pool.property_names.items.len or
                            start + prop_count > pool.property_offsets.items.len)
                        {
                            try writer.writeByte('}');
                            return;
                        }
                        const names = pool.property_names.items[start..][0..prop_count];
                        const offsets = pool.property_offsets.items[start..][0..prop_count];

                        for (names, offsets) |prop_name, prop_offset| {
                            const v = obj.getSlot(prop_offset);
                            if (v.isUndefined()) continue;

                            // Get property name from atom table
                            const name = ctx.atoms.getName(prop_name) orelse continue;

                            if (!first) try writer.writeByte(',');
                            first = false;

                            try json_utils.writeJsonString(writer, name);
                            try writer.writeByte(':');
                            try writeJsonDepth(ctx, v, writer, depth + 1);
                        }
                    }
                }
            }
            try writer.writeByte('}');
        }
    } else {
        try writer.writeAll("null");
    }
}

// ============================================================================
// Tests
// ============================================================================

test "createResponse" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const resp = try createResponse(ctx, "Hello", 200, "text/plain");
    try std.testing.expect(resp.isObject());

    const resp_obj = object.JSObject.fromValue(resp);
    if (ctx.http.shapes) |shapes| {
        try std.testing.expectEqual(shapes.response.class_idx, resp_obj.hidden_class_idx);
    }
    const status_atom = try ctx.atoms.intern("status");
    const pool = ctx.hidden_class_pool.?;
    const status = resp_obj.getProperty(pool, status_atom);
    try std.testing.expect(status != null);
    try std.testing.expectEqual(@as(i32, 200), status.?.getInt());
}

test "cached status text matches canonical lookup" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    // `HttpCache.statusText` caches exactly these 10 canonical HTTP status codes.
    const expected_cached = [_]u16{ 200, 201, 204, 301, 302, 400, 401, 403, 404, 500 };
    var observed_buf: [expected_cached.len]u16 = undefined;
    var observed: usize = 0;
    for (100..600) |raw_status| {
        const status: u16 = @intCast(raw_status);
        if (ctx.getCachedStatusText(status)) |cached| {
            try std.testing.expectEqualStrings(statusTextFor(status), cached.data());
            try std.testing.expect(observed < observed_buf.len);
            observed_buf[observed] = status;
            observed += 1;
        }
    }
    try std.testing.expectEqualSlices(u16, &expected_cached, observed_buf[0..observed]);
}

test "Response helpers normalize invalid status" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const init_obj = try ctx.createObject(null);
    try ctx.setPropertyChecked(init_obj, .status, value.JSValue.fromInt(42));
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    const text_val = try ctx.createString("hello");
    const resp = try responseText(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        text_val,
        init_obj.toValue(),
    });
    const resp_obj = object.JSObject.fromValue(resp);
    const pool = ctx.hidden_class_pool.?;
    const status_opt = resp_obj.getProperty(pool, .status);
    try std.testing.expect(status_opt != null);
    const status = status_opt.?;
    try std.testing.expect(status.isInt());
    try std.testing.expectEqual(@as(i32, 500), status.getInt());

    const redirect = try responseRedirect(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        try ctx.createString("/next"),
        value.JSValue.fromInt(-1),
    });
    const redirect_obj = object.JSObject.fromValue(redirect);
    const redirect_status_opt = redirect_obj.getProperty(pool, .status);
    try std.testing.expect(redirect_status_opt != null);
    const redirect_status = redirect_status_opt.?;
    try std.testing.expect(redirect_status.isInt());
    try std.testing.expectEqual(@as(i32, 500), redirect_status.getInt());
}

const ReaderHarness = struct {
    arena: std.heap.ArenaAllocator,
    gc: @import("gc.zig").GC,
    ctx: *context.Context,

    fn deinit(self: *ReaderHarness) void {
        self.ctx.deinit();
        self.gc.deinit();
        self.arena.deinit();
    }
};

fn readerHarness() !*ReaderHarness {
    const gc = @import("gc.zig");
    const rh = try std.testing.allocator.create(ReaderHarness);
    rh.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const allocator = rh.arena.allocator();
    rh.gc = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    rh.ctx = try context.Context.init(allocator, &rh.gc, .{});
    return rh;
}

fn releaseReaderHarness(rh: *ReaderHarness) void {
    rh.deinit();
    std.testing.allocator.destroy(rh);
}

/// A request-shaped object carrying `body`, or carrying none when `body` is
/// null - which is what the runtime writes for a request without one.
fn fakeRequest(rh: *ReaderHarness, body: ?[]const u8) !value.JSValue {
    const pool = rh.ctx.hidden_class_pool.?;
    const req = try rh.ctx.createObject(null);
    const body_val: value.JSValue = if (body) |text|
        try rh.ctx.createString(text)
    else
        value.JSValue.undefined_val;
    try req.setProperty(rh.ctx.allocator, pool, object.Atom.body, body_val);
    return req.toValue();
}

fn readerField(rh: *ReaderHarness, result: value.JSValue, name: []const u8) !value.JSValue {
    const outer = object.JSObject.fromValue(result);
    const payload = outer.inline_slots[object.JSObject.Slots.RESULT_VALUE];
    if (!payload.isObject()) return error.TestExpectedErrorRecord;
    const pool = rh.ctx.hidden_class_pool.?;
    const atom = try rh.ctx.atoms.intern(name);
    return object.JSObject.fromValue(payload).getProperty(pool, atom) orelse value.JSValue.undefined_val;
}

fn isOk(result: value.JSValue) bool {
    return object.JSObject.fromValue(result).inline_slots[object.JSObject.Slots.RESULT_IS_OK].isTrue();
}

test "requestBody is total and an absent body is zero octets" {
    const rh = try readerHarness();
    defer releaseReaderHarness(rh);

    const bytes = @import("bytes.zig");
    const with_body = try requestBody(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, "hi")});
    try std.testing.expectEqualSlices(u8, "hi", bytes.data(bytes.asBytes(with_body).?));

    // Absent and empty are both zero octets, which is why this one cannot
    // fail: the distinction between them is what `requestText` reports.
    const absent = try requestBody(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, null)});
    try std.testing.expect(bytes.isBytes(absent));
    try std.testing.expectEqual(@as(u32, 0), bytes.length(bytes.asBytes(absent).?));
}

test "requestText names an absent body and an undecodable one" {
    const rh = try readerHarness();
    defer releaseReaderHarness(rh);

    const ok = try requestText(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, "hello")});
    try std.testing.expect(isOk(ok));

    const absent = try requestText(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, null)});
    try std.testing.expect(!isOk(absent));
    try std.testing.expectEqualStrings(
        "absent",
        helpers.getStringDataCtx(try readerField(rh, absent, "kind"), rh.ctx).?,
    );

    // Nothing upstream validates that a body is UTF-8, so this arm is
    // reachable, and it reports where the sequence fails rather than at 0.
    const bad = try requestText(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{
        try fakeRequest(rh, &[_]u8{ 'o', 'k', 0x80 }),
    });
    try std.testing.expect(!isOk(bad));
    try std.testing.expectEqualStrings(
        "invalid-encoding",
        helpers.getStringDataCtx(try readerField(rh, bad, "kind"), rh.ctx).?,
    );
    try std.testing.expectEqualStrings(
        "utf-8",
        helpers.getStringDataCtx(try readerField(rh, bad, "encoding"), rh.ctx).?,
    );
    try std.testing.expectEqual(@as(i32, 2), (try readerField(rh, bad, "offset")).getInt());
}

test "requestJson applies the body rules first and the JSON rules after" {
    const rh = try readerHarness();
    defer releaseReaderHarness(rh);

    const ok = try requestJson(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{
        try fakeRequest(rh, "{\"a\":1}"),
    });
    try std.testing.expect(isOk(ok));

    // An absent body is a BodyError, before any parse is attempted.
    const absent = try requestJson(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, null)});
    try std.testing.expect(!isOk(absent));
    try std.testing.expectEqualStrings(
        "absent",
        helpers.getStringDataCtx(try readerField(rh, absent, "kind"), rh.ctx).?,
    );

    // A present body that is not JSON is a JsonError, from spec 6.4's own
    // rules - the same `parseJson` runs, not a second copy of them.
    const bad = try requestJson(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{try fakeRequest(rh, "{oops}")});
    try std.testing.expect(!isOk(bad));
    try std.testing.expectEqualStrings(
        "invalid-syntax",
        helpers.getStringDataCtx(try readerField(rh, bad, "kind"), rh.ctx).?,
    );
}

test "requestJson refuses a raw newline inside a JSON string" {
    const rh = try readerHarness();
    defer releaseReaderHarness(rh);

    const result = try requestJson(@ptrCast(rh.ctx), value.JSValue.undefined_val, &.{
        try fakeRequest(rh, "{\"a\":\"line\nbreak\"}"),
    });
    try std.testing.expect(!isOk(result));
    const kind = helpers.getStringDataCtx(try readerField(rh, result, "kind"), rh.ctx) orelse
        return error.TestExpectedString;
    try std.testing.expectEqualStrings(
        "invalid-syntax",
        kind,
    );
    try std.testing.expectEqual(@as(i32, 10), (try readerField(rh, result, "offset")).getInt());
}

test "a Dict serializes its entries rather than as an empty object" {
    // `writeJson` walked hidden-class properties and a Dict has none, so
    // `Response.json({ config: d })` served `{"config":{}}` - every key and
    // value dropped, with a 200 and no diagnostic. Measured through the real
    // encoder, not the arm in isolation.
    const rh = try readerHarness();
    defer releaseReaderHarness(rh);

    const dict = @import("dict.zig");
    var d = try dict.empty(rh.ctx);
    d = try dict.set(rh.ctx, d, try rh.ctx.createString("b"), value.JSValue.fromInt(2));
    d = try dict.set(rh.ctx, d, try rh.ctx.createString("a"), try rh.ctx.createString("x"));

    const wrapper = try rh.ctx.createObject(null);
    const pool = rh.ctx.hidden_class_pool.?;
    try wrapper.setProperty(rh.ctx.allocator, pool, try rh.ctx.atoms.intern("config"), value.JSValue.fromPtr(d));

    const json = try valueToJsonString(rh.ctx, wrapper.toValue());
    const text = json.data();

    // Insertion order, which is what spec 6.2 promises and what makes the
    // encoding deterministic.
    try std.testing.expectEqualStrings("{\"config\":{\"b\":2,\"a\":\"x\"}}", text);
}

test "escapeHtml" {
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();

    try escapeHtml("<script>alert('xss')</script>", &writer.writer);
    try std.testing.expectEqualStrings("&lt;script&gt;alert('xss')&lt;/script&gt;", writer.written());
}

test "isVoidElement" {
    try std.testing.expect(isVoidElement("br"));
    try std.testing.expect(isVoidElement("img"));
    try std.testing.expect(isVoidElement("input"));
    try std.testing.expect(!isVoidElement("div"));
    try std.testing.expect(!isVoidElement("span"));
}

test "valueToJsonString basic" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    // Integer
    {
        const json = (try valueToJsonString(ctx, value.JSValue.fromInt(42))).data();
        try std.testing.expectEqualStrings("42", json);
    }

    // Min i32 regression
    {
        const json = (try valueToJsonString(ctx, value.JSValue.fromInt(std.math.minInt(i32)))).data();
        try std.testing.expectEqualStrings("-2147483648", json);
    }

    // Boolean
    {
        const json = (try valueToJsonString(ctx, value.JSValue.true_val)).data();
        try std.testing.expectEqualStrings("true", json);
    }

    // Null
    {
        const json = (try valueToJsonString(ctx, value.JSValue.null_val)).data();
        try std.testing.expectEqualStrings("null", json);
    }
}

test "valueToJsonString object with properties" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    // Create object with two properties: {hello: "world", count: 42}
    const pool = ctx.hidden_class_pool.?;
    const obj = try object.JSObject.create(allocator, ctx.root_class_idx, null, pool);

    const hello_atom = try ctx.atoms.intern("hello");
    const hello_str = try string.createString(allocator, "world");
    try ctx.setPropertyChecked(obj, hello_atom, value.JSValue.fromPtr(hello_str));

    const count_atom = try ctx.atoms.intern("count");
    try ctx.setPropertyChecked(obj, count_atom, value.JSValue.fromInt(42));

    const json = (try valueToJsonString(ctx, obj.toValue())).data();

    // Must contain both properties
    try std.testing.expect(std.mem.find(u8, json, "\"hello\":\"world\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"count\":42") != null);
    // Must start and end with braces
    try std.testing.expect(json.len >= 2);
    try std.testing.expectEqual(@as(u8, '{'), json[0]);
    try std.testing.expectEqual(@as(u8, '}'), json[json.len - 1]);
}

test "renderToString with attributes and nested elements" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    // props = { href: "/api/health" }
    const props = try object.JSObject.create(allocator, ctx.root_class_idx, null, ctx.hidden_class_pool);
    const href_atom = try ctx.atoms.intern("href");
    const href_str = try string.createString(allocator, "/api/health");
    try ctx.setPropertyChecked(props, href_atom, value.JSValue.fromPtr(href_str));

    // child text
    const child_str = try string.createString(allocator, "GET /api/health");
    const child_val = value.JSValue.fromPtr(child_str);

    // tag "a"
    const tag_str = try string.createString(allocator, "a");
    const tag_val = value.JSValue.fromPtr(tag_str);

    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        tag_val,
        props.toValue(),
        child_val,
    });

    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node});
    const rendered_str = rendered.toPtr(string.JSString).data();

    try std.testing.expectEqualStrings(
        "<a href=\"/api/health\">GET /api/health</a>",
        rendered_str,
    );
}

test "h flattens array children" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const child_arr = try ctx.createArray();
    child_arr.prototype = ctx.array_prototype;

    const child1 = try ctx.createString("a");
    const child2 = try ctx.createString("b");
    try ctx.setIndexChecked(child_arr, 0, child1);
    try ctx.setIndexChecked(child_arr, 1, child2);
    child_arr.setArrayLength(2);

    const tag_val = try ctx.createString("div");

    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        tag_val,
        value.JSValue.undefined_val,
        child_arr.toValue(),
    });

    const pool = ctx.hidden_class_pool.?;
    const node_obj = object.JSObject.fromValue(node);
    const children_val_opt = node_obj.getProperty(pool, .children);
    try std.testing.expect(children_val_opt != null);
    const children_val = children_val_opt.?;
    try std.testing.expect(children_val.isObject());
    const children_obj = object.JSObject.fromValue(children_val);
    try std.testing.expectEqual(@as(u32, 2), children_obj.getArrayLength());
}

test "renderToString flattens nested children arrays" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const child_arr = try ctx.createArray();
    child_arr.prototype = ctx.array_prototype;

    const child1 = try ctx.createString("a");
    const child2 = try ctx.createString("b");
    try ctx.setIndexChecked(child_arr, 0, child1);
    try ctx.setIndexChecked(child_arr, 1, child2);
    child_arr.setArrayLength(2);

    const tag_val = try ctx.createString("div");

    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        tag_val,
        value.JSValue.undefined_val,
        child_arr.toValue(),
    });

    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node});
    try std.testing.expectEqualStrings("<div>ab</div>", rendered.toPtr(string.JSString).data());
}

test "renderToString handles string slices" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const parent = try string.createString(allocator, "hello");
    const slice = try string.createSlice(allocator, parent, 1, 3); // "ell"

    const tag_val = try ctx.createString("div");

    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        tag_val,
        value.JSValue.undefined_val,
        value.JSValue.fromPtr(slice),
    });

    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node});
    try std.testing.expectEqualStrings("<div>ell</div>", rendered.toPtr(string.JSString).data());
}

test "Hybrid: h and renderToString accept arena values" {
    const gc = @import("gc.zig");
    const heap_mod = @import("heap.zig");
    const arena_mod = @import("arena.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var heap_state = heap_mod.Heap.init(allocator, .{});
    defer heap_state.deinit();
    gc_state.setHeap(&heap_state);

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    var req_arena = try arena_mod.Arena.init(allocator, .{ .size = 4096 });
    defer req_arena.deinit();
    var hybrid = arena_mod.HybridAllocator{
        .persistent = allocator,
        .arena = &req_arena,
    };
    ctx.setHybridAllocator(&hybrid);

    const tag_val = try ctx.createString("div");
    const child_val = try ctx.createString("hello");

    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{
        tag_val,
        value.JSValue.undefined_val,
        child_val,
    });

    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node});
    try std.testing.expect(rendered.isString());
    try std.testing.expectEqualStrings("<div>hello</div>", rendered.toPtr(string.JSString).data());
}

/// A string wrapped in `levels` single-element arrays.
fn nestedArray(ctx: *context.Context, levels: u32) !value.JSValue {
    var v = try ctx.createString("x");
    var i: u32 = 0;
    while (i < levels) : (i += 1) {
        const arr = try ctx.createArray();
        arr.prototype = ctx.array_prototype;
        try ctx.setIndexChecked(arr, 0, v);
        arr.setArrayLength(1);
        v = arr.toValue();
    }
    return v;
}

test "renderToString refuses nesting past the render limit" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gc_state = try gc.GC.init(arena.allocator(), .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(arena.allocator(), &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    const too_deep = try nestedArray(ctx, 600);
    try std.testing.expectError(error.RenderDepthExceeded, renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{too_deep}));
}

test "renderToString renders nesting one below the render limit" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gc_state = try gc.GC.init(arena.allocator(), .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(arena.allocator(), &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    const deep = try nestedArray(ctx, 511);
    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{deep});
    try std.testing.expectEqualStrings("x", rendered.toPtr(string.JSString).data());
}

test "h refuses children nested past the render limit" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gc_state = try gc.GC.init(arena.allocator(), .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(arena.allocator(), &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    const tag_val = try ctx.createString("div");
    const too_deep = try nestedArray(ctx, 600);
    try std.testing.expectError(error.RenderDepthExceeded, h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{ tag_val, value.JSValue.undefined_val, too_deep }));
}

test "h flattens children nested one below the render limit" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gc_state = try gc.GC.init(arena.allocator(), .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(arena.allocator(), &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    const tag_val = try ctx.createString("div");
    const deep = try nestedArray(ctx, 511);
    const node = try h(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{ tag_val, value.JSValue.undefined_val, deep });
    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node});
    try std.testing.expectEqualStrings("<div>x</div>", rendered.toPtr(string.JSString).data());
}

test "renderToString refuses raw children nested past the render limit" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var gc_state = try gc.GC.init(arena.allocator(), .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(arena.allocator(), &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    // Build the vnode directly: h() would flatten the nesting away.
    const node = try ctx.createObject(null);
    try ctx.setPropertyChecked(node, .tag, try ctx.createString("script"));
    try ctx.setPropertyChecked(node, .props, value.JSValue.null_val);
    try ctx.setPropertyChecked(node, .children, try nestedArray(ctx, 600));
    try std.testing.expectError(error.RenderDepthExceeded, renderToString(ctx_ptr, value.JSValue.undefined_val, &[_]value.JSValue{node.toValue()}));
}

test "writeJson escapes object keys, renderToString handles floats/SliceString/reentrancy, and responseConstructor accepts SliceString" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();
    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();
    const ctx_ptr: *anyopaque = @ptrCast(@alignCast(ctx));

    // Escaped object key in writeJson
    const obj = try ctx.createObject(null);
    const bad_key = try ctx.atoms.intern("a\"b\\c\nd");
    try ctx.setPropertyChecked(obj, bad_key, value.JSValue.fromInt(1));
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try writeJson(ctx, obj.toValue(), &aw.writer, 0);
    try std.testing.expectEqualStrings("{\"a\\\"b\\\\c\\nd\":1}", aw.written());

    // SliceString in responseConstructor and renderNode/renderAttributes + floats
    const parent = try ctx.createStringPtr("hello span world");
    const tag_slice = try ctx.createSlicePtr(parent, 6, 4); // "span"
    const body_slice = try ctx.createSlicePtr(parent, 0, 5); // "hello"
    const resp = try responseConstructor(ctx_ptr, value.JSValue.undefined_val, &.{value.JSValue.fromPtr(body_slice)});
    const resp_obj = object.JSObject.fromValue(resp);
    try std.testing.expectEqualStrings("hello", resp_obj.getProperty(ctx.hidden_class_pool.?, .body).?.stringBytes().?);

    const props = try ctx.createObject(null);
    const title_atom = try ctx.atoms.intern("title");
    const weight_atom = try ctx.atoms.intern("data-w");
    try ctx.setPropertyChecked(props, title_atom, value.JSValue.fromPtr(body_slice));
    try ctx.setPropertyChecked(props, weight_atom, value.JSValue.fromFloat(2.5));
    const vnode = try h(ctx_ptr, value.JSValue.undefined_val, &.{
        value.JSValue.fromPtr(tag_slice),
        props.toValue(),
        value.JSValue.fromFloat(1.5),
    });
    const rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &.{vnode});
    try std.testing.expectEqualStrings("<span title=\"hello\" data-w=\"2.5\">1.5</span>", rendered.stringBytes().?);

    // Reentrant renderToString inside a function component preserves outer output
    const reentrant_cb = struct {
        fn call(cb_ctx: *context.Context, _: *object.JSObject, _: []const value.JSValue) anyerror!value.JSValue {
            const inner_text = try cb_ctx.createString("INNER");
            const inner_html = try renderToString(@ptrCast(cb_ctx), value.JSValue.undefined_val, &.{inner_text});
            return inner_html;
        }
    }.call;
    setCallFunctionCallback(ctx, reentrant_cb);
    defer clearCallFunctionCallback(ctx);
    const comp = try ctx.createObject(null);
    comp.flags.is_callable = true;
    const outer_node = try h(ctx_ptr, value.JSValue.undefined_val, &.{
        try ctx.createString("div"),
        value.JSValue.null_val,
        try ctx.createString("BEFORE-"),
        try h(ctx_ptr, value.JSValue.undefined_val, &.{ comp.toValue(), value.JSValue.null_val }),
        try ctx.createString("-AFTER"),
    });
    const outer_rendered = try renderToString(ctx_ptr, value.JSValue.undefined_val, &.{outer_node});
    try std.testing.expectEqualStrings("<div>BEFORE-INNER-AFTER</div>", outer_rendered.stringBytes().?);
}

test "valueToJsonString refuses non-string Dict key with NonStringDictKey" {
    const gc = @import("gc.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var gc_state = try gc.GC.init(allocator, .{ .nursery_size = 8192 });
    defer gc_state.deinit();

    var ctx = try context.Context.init(allocator, &gc_state, .{});
    defer ctx.deinit();

    const empty = try dict_mod.empty(ctx);
    const bad = try dict_mod.set(ctx, empty, value.JSValue.fromInt(1), value.JSValue.fromInt(2));
    try std.testing.expectError(error.NonStringDictKey, valueToJsonString(ctx, bad.toValue()));
}
