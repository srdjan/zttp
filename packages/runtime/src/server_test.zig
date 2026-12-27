//! test-server: integration suite for the HTTP server / runtime facade.
//!
//! This is the Phase 0b gate for the engine/runtime facade refactor. It tests
//! the server through PUBLIC entry points only:
//!   - `Server.init` / `Server.deinit` lifecycle (server.zig)
//!   - `HandlerPool.executeHandler` / `.executeHandlerBorrowed` request flow,
//!     pool occupancy via `.getInUse` / `.max_size` (engine_adapter facade)
//!     instead of poking `zq.interpreter.*` globals directly.
//!
//! It deliberately does NOT reach into interpreter internals.
//!
//! Track-B1 runtime features have landed in pieces. The tests below keep the
//! public coverage honest: timeout handling is exercised through HandlerPool,
//! while shutdown, probe routing, keep-alive, and panic isolation still need
//! accept-path or E2E coverage where noted.

const std = @import("std");

const server = @import("server.zig");
const engine = @import("engine_adapter.zig");
const http_types = @import("http_types.zig");
const contract_runtime = @import("contract_runtime.zig");
const incident_log = @import("incident_log.zig");
const fault_explain = @import("fault_explain.zig");
const attest_header_strings = @import("attest/header_strings.zig");
const server_response = @import("server_response.zig");
const attest_well_known = @import("attest/well_known.zig");
const pcc = @import("zttp_proof_checker");
const unchecked = @import("unchecked_bytecode.zig");
const CheckedSource = @import("checked_source.zig").CheckedSource;
const zts = @import("zts");

const Server = server.Server;
const ServerConfig = server.ServerConfig;
const HandlerPool = engine.HandlerPool;
const RuntimeConfig = engine.RuntimeConfig;
const HttpRequestOwned = http_types.HttpRequestOwned;
const HttpResponse = http_types.HttpResponse;

/// Build an owned GET request with no body. Caller deinits.
fn getRequest(allocator: std.mem.Allocator, url: []const u8) !HttpRequestOwned {
    return .{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, url),
        .headers = .empty,
        .body = null,
    };
}

// ===========================================================================
// Server lifecycle (public init/deinit surface)
// ===========================================================================

test "Server.init/deinit round-trips an inline handler without leaking" {
    const allocator = std.testing.allocator;
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req: Request): Response { return Response.text('ok'); }" },
        .log_requests = false,
        .pool_size = 1,
    });
    defer srv.deinit();

    // init must not start the listener or pool; those are start()'s job.
    try std.testing.expect(srv.pool == null);
    try std.testing.expect(!srv.running.load(.acquire));
}

test "Server.init auto-sizes the pool when pool_size is zero" {
    const allocator = std.testing.allocator;
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req: Request): Response { return Response.text('ok'); }" },
        .log_requests = false,
        .pool_size = 0,
    });
    defer srv.deinit();
    // Twice the CPU count, clamped to 8..128.
    const cpus = try std.Thread.getCpuCount();
    try std.testing.expectEqual(std.math.clamp(cpus * 2, 8, 128), srv.config.pool_size);
}

test "Server.start rejects a malformed present contract" {
    const allocator = std.testing.allocator;
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req: Request): Response { return Response.text('ok'); }" },
        .contract_json = "{not-json",
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer srv.deinit();

    // The contract is now read through the shared codec, which reports
    // error.InvalidJson where the runtime's own reader reported std.json's
    // error.SyntaxError. The outcome is unchanged: a malformed contract is
    // refused and the binary does not serve. Neither call site switches on the
    // value; server.zig logs it and returns it.
    try std.testing.expectError(error.InvalidJson, srv.start());
}

test "Server.start accepts an absent contract" {
    const allocator = std.testing.allocator;
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req: Request): Response { return Response.text('ok'); }" },
        .contract_json = null,
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer srv.deinit();

    try srv.start();
    try std.testing.expect(srv.pool != null);
}

// ===========================================================================
// Handler execution: happy path (HandlerPool public surface)
// ===========================================================================

test "executeHandler returns 200 with the handler body" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.json({ ok: true }); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);

    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"ok\":true") != null);
}

test "executeHandler echoes request method and url back to the handler" {
    const allocator = std.heap.c_allocator;
    // `req.url` is the raw path here (the subset has no `new URL`); the runtime
    // surfaces the request line as method + url.
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text([req.method, ' ', req.url].join('')); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    var req = try getRequest(allocator, "/widgets");
    defer req.deinit(allocator);

    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("GET /widgets", resp.body);
}

test "pool occupancy is zero before and after a completed request" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<server-test>",
        2,
        0,
    );
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
    try std.testing.expect(pool.max_size == 2);

    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    resp.deinit();

    // The runtime is returned to the pool, so occupancy settles back to zero.
    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
}

// ===========================================================================
// Handler execution: error paths
// ===========================================================================

test "an early return guard answers with the guard response" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { if (req.method !== 'POST') { return Response.text('method not allowed', { status: 405 }); } return Response.text('ok'); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    var req = try getRequest(allocator, "/"); // GET -> guard fails
    defer req.deinit(allocator);

    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 405), resp.status);
    try std.testing.expectEqualStrings("method not allowed", resp.body);
}

test "a failed assert call without a message answers without the frame's values" {
    // `halt` returns the stack top. Before the fix a failed assert call sent
    // whatever the frame left there, here the local `s`, as a 200 body.
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "import { assert } from 'zttp:core'; function handler(req: Request): Response { const s = 'held-in-a-local'; assert(req.method === 'POST'); return Response.text(s.length > 0 ? 'ok' : 'empty'); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    var req = try getRequest(allocator, "/"); // GET -> assert fails
    defer req.deinit(allocator);

    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 500), resp.status);
    try std.testing.expectEqualStrings(
        "The compiler did not claim exhaustive_returns for this response path. The handler returned something other than a Response.",
        resp.body,
    );
}

test "fluent match preserves descriptors and selected callback execution" {
    const allocator = std.heap.c_allocator;
    const source =
        \\import { assert, match, P } from "zttp:core";
        \\import { dictEmpty } from "zttp:collections";
        \\function kind(value: unknown): string {
        \\  return match(value)
        \\    .with(P.boolean, (): string => "boolean")
        \\    .with(P.number, (): string => "number")
        \\    .with(P.string, (): string => "string")
        \\    .with(P.array, (): string => "array")
        \\    .with(P.Dict, (): string => "Dict")
        \\    .with(P.Bytes, (): string => "Bytes")
        \\    .otherwise((): string => "other");
        \\}
        \\function presence(value: unknown): string {
        \\  return match(value).with({ value: P.present }, (): string => "present").otherwise((): string => "absent");
        \\}
        \\function pair(value: unknown): string {
        \\  return match(value).with([P.any, P.any], (): string => "pair").otherwise((): string => "other");
        \\}
        \\function fail(): string {
        \\  assert(false);
        \\  return "failed";
        \\}
        \\function selected(value: string): string {
        \\  return match(value).with("GET", (): string => "selected").otherwise((): string => fail());
        \\}
        \\function handler(req: Request): Proof<Response, "cost_bounded"> {
        \\  const empty = dictEmpty();
        \\  const bytes = requestBody(req);
        \\  const kinds = [kind(true), kind(3), kind("x"), kind([1]), kind(empty), kind(bytes), kind(undefined), kind(null)].join(",");
        \\  const fields = [presence({ value: null }), presence({ value: undefined }), presence({})].join(",");
        \\  const arrays = [pair([1, 2]), pair([1]), pair([1, 2, 3])].join(",");
        \\  return Response.text([kinds, fields, arrays, selected(req.method)].join("|"));
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{}, source, "<server-test>", 1, 0);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings(
        "boolean,number,string,array,Dict,Bytes,other,other|present,absent,absent|pair,other,other|selected",
        resp.body,
    );
}

test "a nonselected fluent callback has no observable action" {
    const allocator = std.heap.c_allocator;
    const source =
        \\import { match } from "zttp:core";
        \\function dirty(req: Request): string {
        \\  req.headers.set("x-match-probe", "dirty");
        \\  return "nonselected";
        \\}
        \\function handler(req: Request): Proof<Response, "cost_bounded"> {
        \\  req.headers.set("x-match-probe", "clean");
        \\  const selected = match(req.method)
        \\    .with("GET", (): string => "selected")
        \\    .otherwise((): string => dirty(req));
        \\  const observed = req.headers.get("x-match-probe") ?? "missing";
        \\  return Response.text([selected, observed].join("|"));
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{}, source, "<server-test>", 1, 0);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("selected|clean", resp.body);
}

test "equal local brand names execute as distinct module identities" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source =
        \\import type { Nominal } from "zttp:core";
        \\import { nominal } from "zttp:core";
        \\import { makeId } from "./foreign.ts";
        \\declare const idBrand: unique symbol;
        \\type Id = Nominal<string, typeof idBrand>;
        \\function handler(req: Request): Proof<Response, "read_only"> {
        \\  const local: Id = nominal<Id>("local");
        \\  const foreign = makeId();
        \\  return Response.text([String(local), String(foreign)].join("|"));
        \\}
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = source });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "foreign.ts", .data =
        \\import type { Nominal } from "zttp:core";
        \\import { nominal } from "zttp:core";
        \\declare const idBrand: unique symbol;
        \\type Id = Nominal<string, typeof idBrand>;
        \\export function makeId(): Proof<Id, "read_only"> {
        \\  return nominal<Id>("foreign");
        \\}
    });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    var pool = try HandlerPool.init(allocator, .{}, source, handler_path, 1, 0);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("local|foreign", resp.body);
}

// unchecked-bytecode guard: the checker refuses an untyped helper and handler (ZTS203, ZTS601, ZTS600); closure slot reuse still must hold.
test "a closure that escapes a block keeps its binding, not a reused slot" {
    // A closed block gave its slots to later bindings even when a closure
    // still held an open upvalue on one, so the closure read the later value.
    // The loop form reaches the same state through `break`, which jumps past
    // the per-iteration close at the back edge.
    const allocator = std.heap.c_allocator;
    const sources = [_][]const u8{
        "function keep(f) { return f; } function handler(req) { let saved = keep(() => 'clean'); if (req.method === 'GET') { const y = 'kept'; saved = keep(() => y); } const other = 'reused'; return Response.text([saved(), other].join('|')); }",
        "function keep(f) { return f; } function handler(req) { let saved = keep(() => 'clean'); const xs = ['kept']; for (const x of xs) { saved = keep(() => x); break; } const other = 'reused'; return Response.text([saved(), other].join('|')); }",
        "function keep(f) { return f; } function handler(req) { let saved = keep(() => 'clean'); if (req.method === 'GET') { if (req.method === 'GET') { const y = 'kept'; saved = keep(() => y); } } const other = 'reused'; return Response.text([saved(), other].join('|')); }",
    };
    for (sources) |source| {
        const bytes = try unchecked.uncheckedBytecodeForTest(allocator, source, &.{ "ZTS203", "ZTS601", "ZTS600" });
        defer allocator.free(bytes);
        var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
        defer pool.deinit();

        var req = try getRequest(allocator, "/");
        defer req.deinit(allocator);

        var resp = try pool.executeHandler(req.asView());
        defer resp.deinit();
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("kept|reused", resp.body);
    }
}

// unchecked-bytecode guard: the checker refuses an untyped handler (ZTS601); the runtime still maps a non-Response to 500.
test "B6: handler returning a non-Response primitive yields 500, not silent empty 200" {
    const allocator = std.heap.c_allocator;
    const bytes = try unchecked.uncheckedBytecodeForTest(allocator, "function handler(req) { return 42; }", &.{"ZTS601"});
    defer allocator.free(bytes);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 500), resp.status);
    // The non-Response 500 is now proof-explained against the exhaustive_returns
    // chip instead of a bare "did not return a Response object" string.
    try std.testing.expect(std.mem.find(u8, resp.body, "exhaustive_returns") != null);
}

// The checker refuses a reserved name (ZTS203). A typed value can still carry one through width subtyping, so the helper throws at run time and the pool reports HandlerError, which the server answers as 500.
test "a reserved Response init header name fails the request" {
    const allocator = std.heap.c_allocator;
    const bytes = try unchecked.uncheckedBytecodeForTest(
        allocator,
        "function handler(req: Request): Response { return Response.json({ ok: true }, { headers: { \"transfer-encoding\": \"chunked\" } }); }",
        &.{"ZTS203"},
    );
    defer allocator.free(bytes);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    try std.testing.expectError(error.HandlerError, pool.executeHandler(req.asView()));
}

test "a Response init header value with a line break fails the request" {
    const allocator = std.heap.c_allocator;
    const bytes = try unchecked.uncheckedBytecodeForTest(
        allocator,
        "function handler(req: Request): Response { return Response.html(\"<p>x</p>\", { headers: { \"x-a\": \"b\\r\\nset-cookie: c=d\" } }); }",
        &.{"ZTS203"},
    );
    defer allocator.free(bytes);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    try std.testing.expectError(error.HandlerError, pool.executeHandler(req.asView()));
}

test "the 500 body names the compiler's claims" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "The compiler did not claim result_safe for this response path. A value was used without narrowing its type.",
        fault_explain.formatMessage(&buf, fault_explain.diagnose(.{ .optional_safe = true }, .type_fault)),
    );
    try std.testing.expectEqualStrings(
        "Possible soundness incident: the handler faulted on a path the compiler claims optional_safe/result_safe. This should be impossible; please report it.",
        fault_explain.formatMessage(&buf, fault_explain.diagnose(.{ .optional_safe = true, .result_safe = true }, .type_fault)),
    );
}

// unchecked-bytecode guard: the checker refuses a call of a missing member (ZTS201, ZTS601, ZTS600); the runtime still logs the soundness incident.
test "a type fault on a path the compiler claims safe writes one incident line" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/incidents.jsonl", .{tmp.sub_path});
    defer allocator.free(log_path);
    const fd = try incident_log.open(allocator, log_path);
    defer std.Io.Threaded.closeFd(fd);

    const bytes = try unchecked.uncheckedBytecodeForTest(allocator, "function handler(req) { const o = { a: 1 }; const f = o.missing; return f(); }", &.{ "ZTS201", "ZTS601", "ZTS600" });
    defer allocator.free(bytes);
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req) { const o = { a: 1 }; const f = o.missing; return f(); }" },
        .pool_size = 1,
        .log_requests = false,
    });
    defer srv.deinit();
    srv.pool = try HandlerPool.initWithEmbedded(allocator, .{ .incident_log_fd = fd }, srv.handler_code, "<incident>", 1, 0, bytes);

    // The compiler claims both guarding chips, and no certificate accepted them.
    var analyzed: engine.HandlerContract = .{
        .handler = .{ .path = try allocator.dupe(u8, "handler.ts"), .line = 1, .column = 0 },
        .routes = .empty,
        .modules = .empty,
        .functions = .empty,
        .env = .{ .literal = .empty, .dynamic = false },
        .egress = .{ .endpoints = .empty, .dynamic = false },
        .cache = .{ .namespaces = .empty, .dynamic = false },
        .sql = .{ .backend = "sqlite", .queries = .empty, .dynamic = false },
        .api = .{
            .schemas = .empty,
            .requests = .{ .schema_refs = .empty, .dynamic = false },
            .auth = .{ .bearer = false, .jwt = false },
            .routes = .empty,
            .schemas_dynamic = false,
            .routes_dynamic = false,
        },
        .verification = null,
        .source_identity = engine.sourceIdentityForPath("handler.ts"),
        .properties = .{
            .pure = false,
            .read_only = false,
            .stateless = false,
            .retry_safe = false,
            .deterministic = false,
            .has_egress = false,
            .result_safe = true,
            .optional_safe = true,
        },
    };
    defer analyzed.deinit(allocator);
    contract_runtime.stampLiveHandlerForTest(&analyzed);
    const validated = try contract_runtime.validate(try contract_runtime.fromHandlerContract(allocator, &analyzed), .{});
    try srv.installSourceContract(validated, &analyzed, null);

    var req = try getRequest(allocator, "/boom");
    defer req.deinit(allocator);
    try std.testing.expectError(error.HandlerTypeFault, srv.pool.?.executeHandler(req.asView()));

    const contents = try tmp.dir.readFileAlloc(std.testing.io, "incidents.jsonl", allocator, .limited(4096));
    defer allocator.free(contents);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"soundness_incident\",\"method\":\"GET\",\"path\":\"/boom\",\"claimed\":[\"optional_safe\",\"result_safe\"],\"detail\":\"NotCallable at 1:73\"}\n",
        contents,
    );
}

// unchecked-bytecode guard: the checker refuses an untyped handler (ZTS601); the runtime still accepts a string return.
test "handler returning a string body yields a 200 with that body" {
    // The non-object/string branch of extractResponseInternal is a supported,
    // documented path: a bare string return becomes the response body.
    const allocator = std.heap.c_allocator;
    const bytes = try unchecked.uncheckedBytecodeForTest(allocator, "function handler(req) { return 'plain body'; }", &.{"ZTS601"});
    defer allocator.free(bytes);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
    defer pool.deinit();

    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);

    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("plain body", resp.body);
}

// unchecked-bytecode guard: the checker refuses an untyped handler with a call of a number (ZTS601, ZTS600); the runtime still releases the slot.
test "executeHandlerBorrowed releases the runtime even when the handler errors" {
    const allocator = std.heap.c_allocator;
    const bytes = try unchecked.uncheckedBytecodeForTest(allocator, "function handler(req) { if (req.path === '/boom') { const x = 1; return x(); } return Response.text('ok'); }", &.{ "ZTS601", "ZTS600" });
    defer allocator.free(bytes);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{}, "", "<server-test>", 1, 0, bytes);
    defer pool.deinit();

    // Error path: handler faults with HandlerTypeFault; pool slot must be released.
    var err_req = try getRequest(allocator, "/boom");
    defer err_req.deinit(allocator);
    try std.testing.expectError(error.HandlerTypeFault, pool.executeHandlerBorrowed(err_req.asView()));
    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());

    // Subsequent borrowed request acquires the released slot and succeeds.
    var ok_req = try getRequest(allocator, "/ok");
    defer ok_req.deinit(allocator);
    {
        var handle = try pool.executeHandlerBorrowed(ok_req.asView());
        defer handle.deinit();
        try std.testing.expectEqual(@as(usize, 1), pool.getInUse());
        try std.testing.expectEqualStrings("ok", handle.response.body);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
}

// ===========================================================================
// Track-B1 coverage and remaining accept-path gaps.
// ===========================================================================

test "B2: per-request timeout aborts a slow handler and recycles slot on the same pool" {
    // Verifies that request_timeout_ms is enforced via cooperative back-edge
    // checking in the interpreter and that the same single-slot pool recycles
    // the timed-out runtime and serves subsequent fast requests cleanly.
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{ .request_timeout_ms = 50 },
        "function handler(req: Request): Proof<Response, \"result_safe\"> { if (req.path === '/slow') { let x = 0; for (const i of range(1000000000)) { x = x + 1; } return Response.text('unreachable'); } return Response.text('alive'); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    var slow_req = try getRequest(allocator, "/slow");
    defer slow_req.deinit(allocator);
    try std.testing.expectError(error.RequestTimeout, pool.executeHandler(slow_req.asView()));
    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
    try std.testing.expectEqual(@as(u64, 1), pool.getMetrics().timeouts);
    try std.testing.expectEqual(@as(u64, 1), pool.getMetrics().recycles);

    // Same pool: the slot was invalidated and rebuilt; a fast request now succeeds.
    var fast_req = try getRequest(allocator, "/fast");
    defer fast_req.deinit(allocator);
    var resp = try pool.executeHandler(fast_req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("alive", resp.body);
}

const fib_source = "function fib(n: number): number { if (n < 2) { return n; } return fib(n - 1) + fib(n - 2); }";
const fib_n = "30";
const map_n = 100;

// range() is a lazy iterator without map, and an array literal holds fewer than 255 elements,
// so the callbacks nest three deep over a 100-element literal.
const map_items = blk: {
    @setEvalBranchQuota(100_000);
    var items: []const u8 = "[0";
    for (1..map_n) |i| items = items ++ std.fmt.comptimePrint(",{d}", .{i});
    break :blk items ++ "]";
};

// Sizes measured with request_timeout_ms = 0: each handler runs far past the
// 50 ms deadline used below, and none of them executes a loop back-edge outside
// a native callback.
const slow_recursion_handler = fib_source ++
    "function handler(req: Request): Response { return Response.text(String(fib(" ++ fib_n ++ "))); }";
const slow_map_handler =
    "function addPair(a: number, y: number): number { return a + y; }" ++
    "function handler(req: Request): Response { const xs = " ++ map_items ++ "; const r = xs.map((x: number): number[] => xs.map((z: number): number => xs.reduce(addPair, 0) + xs.reduce(addPair, 0) + xs.reduce(addPair, 0) + xs.reduce(addPair, 0)));" ++
    " return Response.text(String(r.length)); }";
const slow_component_handler = fib_source ++
    "function Comp(props: unknown): unknown { return h('p', {}, String(fib(" ++ fib_n ++ "))); }" ++
    "function handler(req: Request): Proof<Response, \"result_safe\"> { return Response.html(renderToString(h(Comp, {}))); }";

fn expectTimeout(handler_source: []const u8) !void {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{ .request_timeout_ms = 50 }, handler_source, "<server-test>", 1, 0);
    defer pool.deinit();
    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    try std.testing.expectError(error.RequestTimeout, pool.executeHandler(req.asView()));
}

test "a recursive handler with no loop times out" {
    try expectTimeout(slow_recursion_handler);
}

test "nested map callbacks time out" {
    try expectTimeout(slow_map_handler);
}

test "a function component that runs past the deadline times out" {
    try expectTimeout(slow_component_handler);
}

const rate_limit = 5;
const rate_handler = "import { rateCheck } from \"zttp:ratelimit\";" ++
    "function handler(req: Request): Proof<Response, \"result_safe\"> { const r = rateCheck(\"k\", " ++
    std.fmt.comptimePrint("{d}", .{rate_limit}) ++ ", 60); return Response.json({ ok: r.ok }); }";

test "zttp:ratelimit counts across the runtimes held at the same time" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{}, rate_handler, "<server-test>", 4, 0);
    defer pool.deinit();

    var leases: [4]HandlerPool.WorkerRuntimeLease = undefined;
    for (&leases, 0..) |*lease, i| {
        errdefer for (leases[0..i]) |*held| held.deinit();
        lease.* = try pool.acquireWorkerRuntime();
    }
    defer for (&leases) |*lease| lease.deinit();
    for (leases[1..]) |lease| try std.testing.expect(lease.runtime != leases[0].runtime);

    // A per-runtime counter admits `rate_limit` requests on each of the four runtimes.
    var admitted: usize = 0;
    for (0..40) |i| {
        var req = try getRequest(allocator, "/");
        defer req.deinit(allocator);
        var resp = try leases[i % leases.len].runtime.executeHandler(req.asView());
        defer resp.deinit();
        if (std.mem.find(u8, resp.body, "\"ok\":true") != null) admitted += 1;
    }
    try std.testing.expectEqual(@as(usize, rate_limit), admitted);
}

test "zttp:ratelimit survives the recycle of its runtime" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{}, rate_handler, "<server-test>", 4, 0);
    defer pool.deinit();

    // Each runtime recycles after `pooling_thresholds.max_requests` requests. A
    // per-runtime counter restarts at every recycle.
    const requests = 3 * pool.pooling_thresholds.max_requests + 8;
    var admitted: usize = 0;
    for (0..requests) |_| {
        var req = try getRequest(allocator, "/");
        defer req.deinit(allocator);
        var resp = try pool.executeHandler(req.asView());
        defer resp.deinit();
        if (std.mem.find(u8, resp.body, "\"ok\":true") != null) admitted += 1;
    }
    try std.testing.expectEqual(@as(usize, rate_limit), admitted);
    try std.testing.expect(pool.getMetrics().recycles >= 3);
}

const memory_limit_handler =
    \\import { rateCheck } from "zttp:ratelimit";
    \\function handler(req: Request): Response {
    \\  if (req.url === "/rows") {
    \\    let rows: string[] = [];
    \\    for (const i of range(400)) { rows = [...rows, String(i)]; }
    \\    return Response.json({ rows: rows.length });
    \\  }
    \\  if (req.url === "/text") {
    \\    const text = "x".repeat(200000);
    \\    const spent = rateCheck("k", 1, 60);
    \\    return Response.json({ missing: text === undefined, ok: spent.ok });
    \\  }
    \\  const first = rateCheck("k", 1, 60);
    \\  return Response.json({ ok: first.ok });
    \\}
;

fn expectBody(pool: *HandlerPool, url: []const u8, body: []const u8) !void {
    const allocator = std.heap.c_allocator;
    var req = try getRequest(allocator, url);
    defer req.deinit(allocator);
    var resp = try pool.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings(body, resp.body);
}

test "a handler that builds more values than the memory limit fails, and the next request succeeds" {
    const allocator = std.heap.c_allocator;
    var unlimited = try HandlerPool.init(allocator, .{}, memory_limit_handler, "<server-test>", 1, 0);
    defer unlimited.deinit();
    try expectBody(&unlimited, "/rows", "{\"rows\":400}");

    var limited = try HandlerPool.init(allocator, .{ .memory_limit = 128 * 1024 }, memory_limit_handler, "<server-test>", 1, 0);
    defer limited.deinit();
    var req = try getRequest(allocator, "/rows");
    defer req.deinit(allocator);
    try std.testing.expectError(error.HandlerError, limited.executeHandler(req.asView()));
    try expectBody(&limited, "/", "{\"ok\":true}");
}

test "a memory limit above the size of the first arena region admits a request that needs more than the region" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{ .memory_limit = 4 * 1024 * 1024, .arena_size = 64 * 1024 }, memory_limit_handler, "<server-test>", 1, 0);
    defer pool.deinit();
    try expectBody(&pool, "/rows", "{\"rows\":400}");
}

test "a native call that the memory limit refuses stops the handler before its next effect" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{ .memory_limit = 128 * 1024 }, memory_limit_handler, "<server-test>", 1, 0);
    defer pool.deinit();
    var req = try getRequest(allocator, "/text");
    defer req.deinit(allocator);
    try std.testing.expectError(error.HandlerError, pool.executeHandler(req.asView()));
    // The refused request did not reach its `rateCheck`, so the one permit is still free.
    try expectBody(&pool, "/", "{\"ok\":true}");
}

test "B3: Server.shutdown() is safe before start" {
    // This structural edge case complements the real SIGTERM socket test in
    // server.zig, which owns the accept loop and in-flight request machinery.
    const allocator = std.testing.allocator;
    var srv = try Server.init(allocator, .{
        .handler = .{ .inline_code = "function handler(req: Request): Response { return Response.text('ok'); }" },
        .log_requests = false,
        .pool_size = 1,
    });
    defer srv.deinit();
    // Server is not started; shutdown must not crash on nil pool/listener.
    srv.shutdown(100);
    try std.testing.expect(!srv.running.load(.acquire));
}

test "coverage note: health/readiness socket path is exercised in server.zig" {
    // The health/readiness probes intercept in server.zig before the JS handler.
    // The real accept-path coverage lives in server.zig's socket-level probe
    // test. This local note keeps the pool field expectations visible without
    // pretending to dispatch an HTTP request from this module.
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<server-test>",
        2,
        0,
    );
    defer pool.deinit();
    // pool.getInUse() / pool.max_size are the exact fields /_readiness reads.
    try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
    try std.testing.expectEqual(@as(usize, 2), pool.max_size);
}

test "B1: panic isolation: HandlerPanicked quarantines the slot and leaves pool reusable" {
    const runtime_config_mod = @import("runtime_config.zig");
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{ .debug_panic_path = "/boom" },
        "function handler(req: Request): Response { return Response.text('alive'); }",
        "<server-test>",
        1,
        0,
    );
    defer pool.deinit();

    if (comptime runtime_config_mod.debug_hooks_enabled) {
        var panic_req = try getRequest(allocator, "/boom");
        defer panic_req.deinit(allocator);
        try std.testing.expectError(error.HandlerPanicked, pool.executeHandler(panic_req.asView()));
        try std.testing.expectEqual(@as(usize, 0), pool.getInUse());
        try std.testing.expectEqual(@as(u64, 1), pool.getMetrics().panics);
        try std.testing.expectEqual(@as(u64, 1), pool.getMetrics().recycles);
    }

    var ok_req = try getRequest(allocator, "/alive");
    defer ok_req.deinit(allocator);
    var resp = try pool.executeHandler(ok_req.asView());
    defer resp.deinit();
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("alive", resp.body);
}

test "Server.start retains typed prepared evaluation through its handler pool and refuses a type error" {
    const allocator = std.testing.allocator;
    var refused = try Server.init(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { const value: number = \"ok\"; return Response.text(value); }" } },
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer refused.deinit();
    try std.testing.expectError(error.SoundModeViolation, refused.start());
    var srv = try Server.init(allocator, .{
        .handler = .{ .prepared_eval = .{ .code = "function handler(req: Request): Response { const value: string = \"ok\"; return Response.text(value); }" } },
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer srv.deinit();
    try std.testing.expectEqualStrings("<eval>", srv.handler_filename);
    try srv.start();
    var request = try getRequest(allocator, "/");
    defer request.deinit(allocator);
    var response = try srv.pool.?.executeHandler(request.asView());
    defer response.deinit();
    try std.testing.expectEqual(@as(u16, 200), response.status);
    try std.testing.expectEqualStrings("ok", response.body);
}

test "a second server on a busy port fails with AddressInUse and the port reopens after shutdown" {
    const allocator = std.testing.allocator;
    const handler = "function handler(req: Request): Response { return Response.text('ok'); }";
    var first = try Server.init(allocator, .{
        .handler = .{ .inline_code = handler },
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer first.deinit();
    try first.start();
    const port = first.listener.?.socket.address.getPort();

    var second = try Server.init(allocator, .{
        .handler = .{ .inline_code = handler },
        .log_requests = false,
        .pool_size = 1,
        .port = port,
    });
    defer second.deinit();
    try std.testing.expectError(error.AddressInUse, second.start());

    first.shutdown(100);
    var third = try Server.init(allocator, .{
        .handler = .{ .inline_code = handler },
        .log_requests = false,
        .pool_size = 1,
        .port = port,
    });
    defer third.deinit();
    try third.start();
    third.shutdown(100);
}

test {
    _ = @import("example_census_test.zig");
}

test "Zttp-Proofs grades each claim by the checker verdict" {
    const allocator = std.testing.allocator;
    var analyzed: engine.HandlerContract = .{
        .handler = .{ .path = try allocator.dupe(u8, "handler.ts"), .line = 1, .column = 0 },
        .routes = .empty,
        .modules = .empty,
        .functions = .empty,
        .env = .{ .literal = .empty, .dynamic = false },
        .egress = .{ .endpoints = .empty, .dynamic = false },
        .cache = .{ .namespaces = .empty, .dynamic = false },
        .sql = .{ .backend = "sqlite", .queries = .empty, .dynamic = false },
        .api = .{
            .schemas = .empty,
            .requests = .{ .schema_refs = .empty, .dynamic = false },
            .auth = .{ .bearer = false, .jwt = false },
            .routes = .empty,
            .schemas_dynamic = false,
            .routes_dynamic = false,
        },
        .verification = null,
        .source_identity = engine.sourceIdentityForPath("handler.ts"),
        .properties = .{
            .pure = true,
            .read_only = true,
            .stateless = false,
            .retry_safe = false,
            .deterministic = true,
            .has_egress = false,
            .state_isolated = true,
            .idempotent = true,
            .result_safe = true,
            .no_secret_leakage = true,
        },
    };
    defer analyzed.deinit(allocator);
    contract_runtime.stampLiveHandlerForTest(&analyzed);
    var validated = try contract_runtime.validate(try contract_runtime.fromHandlerContract(allocator, &analyzed), .{});
    defer validated.deinit();

    // The verdicts that the production policy produces: its three required
    // properties accepted, two of them derived again by the checker.
    var verdicts: pcc.verdict.PropertyVerdicts = .{};
    verdicts.accept(.response_total, .trusted);
    verdicts.accept(.results_checked, .trusted);
    verdicts.accept(.no_secret_leakage, .tested);
    verdicts.markConsumerChecked(.response_total);
    verdicts.markConsumerChecked(.results_checked);
    const proof = contract_runtime.promote(&validated, .{
        .outcome = .{ .accepted = .{ .grade = .tested, .development_only = false } },
        .provenance = .absent,
        .work_spent = 1,
        .properties = verdicts,
    }, @as([32]u8, @splat(0))) orelse return error.TestUnexpectedResult;

    var headers = try attest_header_strings.build(allocator, validated.properties(), &proof, "jws");
    defer headers.deinit(allocator);
    var buf: [512]u8 = undefined;
    const len = try server_response.appendAttestationHeaders(headers, &buf, 0);
    try std.testing.expectEqualStrings(
        "Zttp-Proofs: checked=response_total, results_checked; accepted=no_secret_leakage; claimed=pure, read_only, deterministic, idempotent, state_isolated\r\nZttp-Attest: sha256=cb5e61154f27d638402bb24f8367f22b01722e22d08225db7af30bdbffca80dc\r\n",
        buf[0..len],
    );

    // The startup log prints these three lists.
    var grades = try attest_header_strings.grade(allocator, validated.properties(), &proof);
    defer grades.deinit(allocator);
    try std.testing.expectEqualStrings("response_total, results_checked", grades.checked);
    try std.testing.expectEqualStrings("no_secret_leakage", grades.accepted);
    try std.testing.expectEqualStrings("pure, read_only, deterministic, idempotent, state_isolated", grades.claimed);
}

test "the well-known attestation document must be revalidated by a cache" {
    const doc: attest_well_known.Doc = .{ .body = "{}", .etag_hex = @splat('a') };
    var buf: [512]u8 = undefined;
    const fresh = try server_response.formatWellKnownHeaders(&doc, false, true, &buf);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\n",
        buf[0..fresh],
    );
    const not_modified = try server_response.formatWellKnownHeaders(&doc, true, false, &buf);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 304 Not Modified\r\nETag: \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n",
        buf[0..not_modified],
    );
}

// ===========================================================================
// Load acceptance: the runtime refuses parse, type, boolean, and strict errors
// ===========================================================================

const AcceptanceRow = enum { inline_code, file_with_import };

/// One load. A `.inline_code` row passes `source` as the handler. A `.file_with_import`
/// row writes a handler that imports `./dep.ts` and passes `source` as that dependency.
const AcceptanceCase = struct {
    row: AcceptanceRow,
    name: []const u8,
    source: []const u8,
};

const acceptance_handler = "function handler(req: Request): Response { return Response.text(\"ok\"); }";
const acceptance_import_handler = "import { helper } from \"./dep.ts\"; function handler(req: Request): Response { return Response.text(helper(1)); }";

// Each control is the same source as the fault that follows it, with one edit.
const acceptance_controls = [_]AcceptanceCase{
    .{ .row = .inline_code, .name = "ZTS601 control", .source = acceptance_handler },
    .{ .row = .inline_code, .name = "ZTS613 control", .source = "function handler(req: Request): Response { let x: number = 1; x = x + 1; return Response.text(\"ok\"); }" },
    .{ .row = .inline_code, .name = "ZTS629 control", .source = acceptance_handler },
    .{ .row = .file_with_import, .name = "ZTS601 control", .source = "export function helper(n: number): string { return \"ok\"; }" },
    .{ .row = .file_with_import, .name = "ZTS613 control", .source = "export function helper(n: number): string { let x: number = n; x = x + 1; return \"ok\"; }" },
    .{ .row = .file_with_import, .name = "ZTS629 control", .source = "export function helper(n: number): string { return \"ok\"; }" },
};

const acceptance_faults = [_]AcceptanceCase{
    .{ .row = .inline_code, .name = "ZTS601", .source = "function handler(req): Response { return Response.text(\"ok\"); }" },
    .{ .row = .inline_code, .name = "ZTS613", .source = "function handler(req: Request): Response { let x: number = 1; x += 1; return Response.text(\"ok\"); }" },
    .{ .row = .inline_code, .name = "ZTS629", .source = "function handler(req: Request): Response { console.log(\"x\"); return Response.text(\"ok\"); }" },
    .{ .row = .file_with_import, .name = "ZTS601", .source = "export function helper(n): string { return \"ok\"; }" },
    .{ .row = .file_with_import, .name = "ZTS613", .source = "export function helper(n: number): string { let x: number = n; x += 1; return \"ok\"; }" },
    .{ .row = .file_with_import, .name = "ZTS629", .source = "export function helper(n: number): string { console.log(\"x\"); return \"ok\"; }" },
};

fn startAcceptanceCase(allocator: std.mem.Allocator, case: AcceptanceCase) !void {
    switch (case.row) {
        .inline_code => {
            var srv = try Server.init(allocator, .{
                .handler = .{ .inline_code = case.source },
                .log_requests = false,
                .pool_size = 1,
                .port = 0,
            });
            defer srv.deinit();
            try srv.start();
        },
        .file_with_import => {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = acceptance_import_handler });
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = case.source });
            const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
            defer allocator.free(handler_path);
            var checked = try CheckedSource.adopt(allocator, handler_path, try zts.file_io.readFile(allocator, handler_path, 1024 * 1024));
            defer checked.deinit(allocator);
            var srv = try Server.init(allocator, .{
                .handler = .{ .checked_file = &checked },
                .log_requests = false,
                .pool_size = 1,
                .port = 0,
            });
            defer srv.deinit();
            try srv.start();
        },
    }
}

test "the load refuses a strict error in the handler and in an import, and loads the control" {
    const allocator = std.testing.allocator;
    for (acceptance_controls) |case| {
        startAcceptanceCase(allocator, case) catch |err| {
            std.debug.print("control {s} in {s} failed with {s}\n", .{ case.name, @tagName(case.row), @errorName(err) });
            return err;
        };
    }
    for (acceptance_faults) |case| {
        startAcceptanceCase(allocator, case) catch |err| {
            if (err == error.SoundModeViolation) continue;
            std.debug.print("fault {s} in {s} gave {s}\n", .{ case.name, @tagName(case.row), @errorName(err) });
            return err;
        };
        std.debug.print("fault {s} in {s} loaded\n", .{ case.name, @tagName(case.row) });
        return error.FaultLoaded;
    }
}

test "Server.init runs the entry bytes that the check read, not the file on disk" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_body = "function handler(req: Request): Response { return Response.text(\"old\"); }";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = old_body });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    var checked = try CheckedSource.adopt(allocator, handler_path, try allocator.dupe(u8, old_body));
    defer checked.deinit(allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "function handler(req: Request): Response { return Response.text(\"new\"); }" });

    var srv = try Server.init(allocator, .{
        .handler = .{ .checked_file = &checked },
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer srv.deinit();
    try srv.start();

    var req = try getRequest(allocator, "/");
    defer req.deinit(allocator);
    var resp = try srv.pool.?.executeHandler(req.asView());
    defer resp.deinit();
    try std.testing.expectEqualStrings("old", resp.body);
}

test "buildDynamicResponseHeader drops reserved handler headers and keeps the server's own" {
    const allocator = std.testing.allocator;
    var response = HttpResponse.init(allocator);
    defer response.deinit();

    response.status = 200;
    response.body = "ok";
    try response.putHeader("X-Test", "one");
    try response.putHeader("Content-Type", "application/json");
    try response.putHeader("X-Zttp-Proof-Cache", "hit");
    try response.putHeader("Zttp-Attest", "forged");
    try response.putHeader("zttp-proofs", "forged");
    try response.putHeader("x-zttp-other", "1");
    try response.putHeader("Keep-Alive", "timeout=5");
    try response.putHeader("Upgrade", "h2c");
    try response.putHeader("TE", "trailers");
    try response.putHeader("Trailer", "x");
    try response.putHeader("Proxy-Authenticate", "Basic");

    const attestation = attest_header_strings.HeaderStrings{
        .proofs_value = "pure",
        .attest_value = "jws",
    };

    var buf: [512]u8 = undefined;
    const len = try server_response.buildDynamicResponseHeader(&buf, &response, true, attestation);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\n" ++
            "X-Test: one\r\n" ++
            "Content-Type: application/json\r\n" ++
            "X-Zttp-Proof-Cache: hit\r\n" ++
            "Zttp-Proofs: pure\r\n" ++
            "Zttp-Attest: jws\r\n" ++
            "Content-Length: 2\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n",
        buf[0..len],
    );
}

// Long enough that a build is still reading a source when the next reload comes.
const reload_helpers = blk: {
    @setEvalBranchQuota(100_000);
    var source: []const u8 = "";
    for (0..100) |i| source = source ++ std.fmt.comptimePrint("function add{d}(x: number): number {{ return x + {d}; }} ", .{ i, i });
    break :blk source;
};
const reload_first = reload_helpers ++ "function handler(req: Request): Response { return Response.text('first'); }";
const reload_second = "function name(): string { return 'second'; } " ++ reload_helpers ++
    "function handler(req: Request): Response { return Response.text(name()); }";

/// Sends requests from its own thread until `stop` is set.
const ReloadTraffic = struct {
    pool: *HandlerPool,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(usize) = .init(0),
    wrong: std.atomic.Value(usize) = .init(0),

    fn run(self: *ReloadTraffic) void {
        while (!self.stop.load(.acquire)) {
            self.requestOnce() catch {
                _ = self.wrong.fetchAdd(1, .monotonic);
            };
            _ = self.done.fetchAdd(1, .release);
        }
    }

    fn requestOnce(self: *ReloadTraffic) !void {
        const allocator = std.heap.c_allocator;
        var req = try getRequest(allocator, "/");
        defer req.deinit(allocator);
        var resp = try self.pool.executeHandler(req.asView());
        defer resp.deinit();
        if (!std.mem.eql(u8, resp.body, "first") and !std.mem.eql(u8, resp.body, "second")) return error.WrongBody;
    }
};

/// Reloads the pool as the server does: a source stays readable until the second
/// reload after it, and is unreadable from then on.
const ReloadSources = struct {
    pool: *HandlerPool,
    current: ?[]u8 = null,
    previous: ?[]u8 = null,

    fn reload(self: *ReloadSources, source: []const u8) !void {
        const next = try std.heap.c_allocator.dupe(u8, source);
        _ = try self.pool.reloadSourceGeneration(next, "<reload>", null, .{ .policy = .{} }, null);
        retire(self.previous);
        self.previous = self.current;
        self.current = next;
    }

    fn retire(source: ?[]u8) void {
        const text = source orelse return;
        @memset(text, 0);
        std.heap.c_allocator.free(text);
    }

    fn deinit(self: *ReloadSources) void {
        retire(self.previous);
        retire(self.current);
    }
};

test "a reload while another thread builds runtimes serves only whole handlers and then the new one" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(allocator, .{}, reload_first, "<reload>", 2, 5_000);
    var sources = ReloadSources{ .pool = &pool };
    defer sources.deinit();
    defer pool.deinit();
    // Each request drops its runtime, so each one also builds a runtime.
    pool.setPoolingPolicy(.ephemeral);
    // Without the cache, each build reads the source for all of its compile time.
    pool.cache_disabled.store(true, .monotonic);

    var traffic = ReloadTraffic{ .pool = &pool };
    const thread = try std.Thread.spawn(.{}, ReloadTraffic.run, .{&traffic});

    var stale: usize = 0;
    for (0..25) |_| {
        // Reload for as long as one request and its builds take.
        const seen = traffic.done.load(.acquire);
        while (traffic.done.load(.acquire) == seen) {
            try sources.reload(reload_first);
            try sources.reload(reload_second);
        }
        var req = try getRequest(allocator, "/");
        defer req.deinit(allocator);
        var resp = try pool.executeHandler(req.asView());
        defer resp.deinit();
        if (!std.mem.eql(u8, resp.body, "second")) stale += 1;
    }
    traffic.stop.store(true, .release);
    thread.join();

    try std.testing.expectEqual(@as(usize, 0), stale);
    try std.testing.expectEqual(@as(usize, 0), traffic.wrong.load(.acquire));
    // A build that runs before its request reports a failure only here.
    try std.testing.expectEqual(@as(u64, 0), pool.getMetrics().prebuild_failures);
}
