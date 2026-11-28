//! Append-only ledger of proof events. One JSONL line per `zttp deploy`
//! and per `dev --watch --prove` swap.
//!
//! Storage: `.zttp/proofs.jsonl`. Lines are appended via POSIX `O_APPEND`;
//! concurrent writers within the PIPE_BUF window (4 KiB on Linux/macOS)
//! cannot tear lines. Lines exceeding that window are safe under a single
//! writer.
//!
//! `ReviewFacts` (from `deploy/review.zig`) is already PII/secret-free, so
//! the ledger inherits that contract.

const std = @import("std");
const builtin = @import("builtin");
const zts = @import("zts");
const review = @import("proofs/review.zig");
const json_util = @import("proofs/json_util.zig");

pub const EventKind = enum {
    deploy,
    swap,
    /// An old row kind. Nothing writes it now, but ledgers on disk hold such
    /// rows and `parseLine` refuses an unknown kind, so the kind stays
    /// readable. The reader does not read the `perf` object in the row.
    perf,
    /// An old row kind. Nothing writes it now, but ledgers on disk hold such
    /// rows and `parseLine` refuses an unknown kind, so the kind stays
    /// readable. The reader does not read the `equivalence` object in the row.
    equivalence,

    pub fn toString(self: EventKind) []const u8 {
        return switch (self) {
            .deploy => "deploy",
            .swap => "swap",
            .perf => "perf",
            .equivalence => "equivalence",
        };
    }

    pub fn fromString(s: []const u8) ?EventKind {
        if (std.mem.eql(u8, s, "deploy")) return .deploy;
        if (std.mem.eql(u8, s, "swap")) return .swap;
        if (std.mem.eql(u8, s, "perf")) return .perf;
        if (std.mem.eql(u8, s, "equivalence")) return .equivalence;
        return null;
    }
};

/// Strings are owned so a parsed event survives independently of the buffer
/// it came from.
pub const Event = struct {
    ts_unix_ms: i64,
    kind: EventKind,
    handler_path: []const u8,
    service_name: ?[]const u8,
    facts: review.ReviewFacts,

    pub fn deinit(self: *Event, allocator: std.mem.Allocator) void {
        allocator.free(self.handler_path);
        if (self.service_name) |s| allocator.free(s);
        self.facts.deinit(allocator);
    }
};

pub fn ledgerPath() []const u8 {
    return ".zttp/proofs.jsonl";
}

fn ensureLedgerDir() !void {
    var io_backend = std.Io.Threaded.init(std.heap.smp_allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io_backend.io(), ".zttp");
}

pub const AppendParams = struct {
    kind: EventKind,
    facts: *const review.ReviewFacts,
    handler_path: []const u8,
    service_name: ?[]const u8 = null,
    /// Override clock for tests; null means read the wall clock.
    now_unix_ms: ?i64 = null,
    /// Present on deploy rows when the contract carries a cost envelope.
    /// `null` total with a body limit means the worst case is unbounded.
    cost_worst_case_total: ?u64 = null,
    cost_worst_case_body_limit: ?u64 = null,
};

pub fn appendEvent(allocator: std.mem.Allocator, params: AppendParams) !void {
    try ensureLedgerDir();

    const ts = params.now_unix_ms orelse defaultNowMs();

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var json: std.json.Stringify = .{ .writer = &aw.writer };
    try json.beginObject();
    try json.objectField("ts");
    try json.write(ts);
    try json.objectField("kind");
    try json.write(params.kind.toString());
    try json.objectField("handlerPath");
    try json.write(params.handler_path);
    if (params.service_name) |name| {
        try json.objectField("serviceName");
        try json.write(name);
    }
    try json.objectField("facts");
    try params.facts.writeJson(&json);
    if (params.cost_worst_case_body_limit) |body_limit| {
        try json.objectField("costWorstCase");
        if (params.cost_worst_case_total) |total| {
            try json.write(total);
        } else {
            try json.write("unbounded");
        }
        try json.objectField("costBodyLimit");
        try json.write(body_limit);
    }
    try json.endObject();
    try aw.writer.writeByte('\n');

    const bytes = aw.writer.buffered();

    const fd = try zts.file_io.openAppend(allocator, ledgerPath());
    defer std.Io.Threaded.closeFd(fd);

    var written: usize = 0;
    while (written < bytes.len) {
        const result = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (result < 0) {
            // SIGCHLD from cleanup of child processes is the common case during deploys.
            if (std.posix.errno(result) == .INTR) continue;
            return error.LedgerWriteFailed;
        }
        if (result == 0) return error.LedgerWriteFailed;
        written += @intCast(result);
    }
}

/// Reads in chronological order (oldest first). A missing ledger file
/// returns an empty slice. Caller frees with `freeEvents`.
pub fn readEvents(allocator: std.mem.Allocator) ![]Event {
    const bytes = zts.file_io.readFile(allocator, ledgerPath(), MAX_LEDGER_BYTES) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc(Event, 0),
        // The ledger is append-only with no rotation, so it grows past the cap
        // on a long-lived dev/CI runner. Rather than brick the entire proofs
        // subsystem with a hard error, read the trailing window (recent events
        // are the useful ones for list/show/diff/watch).
        error.FileTooBig => try zts.file_io.readFileTail(allocator, ledgerPath(), MAX_LEDGER_BYTES),
        else => return err,
    };
    defer allocator.free(bytes);

    var out: std.ArrayList(Event) = .empty;
    errdefer {
        for (out.items) |*ev| ev.deinit(allocator);
        out.deinit(allocator);
    }

    var line_iter = std.mem.splitScalar(u8, bytes, '\n');
    while (line_iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var event = try parseLine(allocator, trimmed);
        errdefer event.deinit(allocator);
        try out.append(allocator, event);
    }

    return try out.toOwnedSlice(allocator);
}

pub fn freeEvents(allocator: std.mem.Allocator, events: []Event) void {
    for (events) |*ev| ev.deinit(allocator);
    allocator.free(events);
}

const MAX_LEDGER_BYTES = 16 * 1024 * 1024;

pub const PollResult = struct {
    events: std.ArrayList(Event) = .empty,
    reset: bool = false,

    pub fn deinit(self: *PollResult, allocator: std.mem.Allocator) void {
        for (self.events.items) |*event| event.deinit(allocator);
        self.events.deinit(allocator);
        self.* = .{};
    }
};

const FileIdentity = struct {
    device: u64,
    inode: u64,
    size: u64,

    fn sameFile(a: FileIdentity, b: FileIdentity) bool {
        return a.device == b.device and a.inode == b.inode;
    }
};

/// Reads the bounded initial history once, then reads only appended bytes.
/// `poll` returns owned events in chronological order.
pub const Follower = struct {
    identity: ?FileIdentity = null,
    offset: u64 = 0,
    partial: std.ArrayList(u8) = .empty,
    awaiting_initial_delimiter: bool = false,

    pub fn deinit(self: *Follower, allocator: std.mem.Allocator) void {
        self.partial.deinit(allocator);
        self.* = .{};
    }

    pub fn poll(self: *Follower, allocator: std.mem.Allocator) !PollResult {
        const fd = openLedgerForRead() catch |err| switch (err) {
            error.FileNotFound => {
                const reset = self.identity != null;
                if (reset) self.resetState();
                return .{ .reset = reset };
            },
            else => return err,
        };
        defer std.Io.Threaded.closeFd(fd);

        const current = try statIdentity(fd);
        const replaced = if (self.identity) |identity| !identity.sameFile(current) else false;
        const truncated = if (self.identity) |_| current.size < self.offset else false;
        if (self.identity == null or replaced or truncated) {
            const reset = self.identity != null;
            self.resetState();
            self.identity = current;
            var result = PollResult{ .reset = reset };
            errdefer result.deinit(allocator);
            try self.readInitial(allocator, fd, current.size, &result.events);
            return result;
        }

        var result = PollResult{};
        errdefer result.deinit(allocator);
        try self.readAppended(allocator, fd, current.size, &result.events);
        self.identity = current;
        return result;
    }

    fn resetState(self: *Follower) void {
        self.identity = null;
        self.offset = 0;
        self.partial.clearRetainingCapacity();
        self.awaiting_initial_delimiter = false;
    }

    fn readInitial(
        self: *Follower,
        allocator: std.mem.Allocator,
        fd: std.c.fd_t,
        file_size: u64,
        events: *std.ArrayList(Event),
    ) !void {
        const start = file_size -| MAX_LEDGER_BYTES;
        const bytes = try readFdRange(allocator, fd, start, file_size);
        defer allocator.free(bytes);

        var data: []const u8 = bytes;
        if (start > 0) {
            const newline = std.mem.findScalar(u8, data, '\n') orelse {
                self.offset = file_size;
                return;
            };
            data = data[newline + 1 ..];
        }

        var line_start: usize = 0;
        while (std.mem.findScalar(u8, data[line_start..], '\n')) |relative_newline| {
            const newline = line_start + relative_newline;
            const line = data[line_start..newline];
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len > 0) {
                var event = try parseLine(allocator, trimmed);
                errdefer event.deinit(allocator);
                try events.append(allocator, event);
            }
            line_start = newline + 1;
        }

        const trailing = data[line_start..];
        const trimmed = std.mem.trim(u8, trailing, " \t\r");
        if (trimmed.len > 0) {
            var event = parseLine(allocator, trimmed) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try self.appendPartial(allocator, trailing);
                    self.offset = file_size;
                    return;
                },
            };
            errdefer event.deinit(allocator);
            try events.append(allocator, event);
            self.awaiting_initial_delimiter = true;
        } else if (trailing.len > 0) {
            try self.appendPartial(allocator, trailing);
        }
        self.offset = file_size;
    }

    fn readAppended(
        self: *Follower,
        allocator: std.mem.Allocator,
        fd: std.c.fd_t,
        file_size: u64,
        events: *std.ArrayList(Event),
    ) !void {
        const read_end = @min(file_size, self.offset +| @as(u64, MAX_LEDGER_BYTES));
        var chunk: [4096]u8 = undefined;
        while (self.offset < read_end) {
            const wanted: usize = @intCast(@min(read_end - self.offset, chunk.len));
            const count = try preadSome(fd, chunk[0..wanted], self.offset);
            if (count == 0) break;
            try self.consumeAppended(allocator, chunk[0..count], events);
            self.offset += count;
        }
    }

    fn consumeAppended(
        self: *Follower,
        allocator: std.mem.Allocator,
        bytes: []const u8,
        events: *std.ArrayList(Event),
    ) !void {
        var remaining = bytes;
        if (self.awaiting_initial_delimiter) {
            const newline = std.mem.findScalar(u8, remaining, '\n') orelse {
                try self.appendPartial(allocator, remaining);
                return;
            };
            try self.appendPartial(allocator, remaining[0..newline]);
            if (std.mem.trim(u8, self.partial.items, " \t\r").len != 0) return error.InvalidLedgerLine;
            self.partial.clearRetainingCapacity();
            self.awaiting_initial_delimiter = false;
            remaining = remaining[newline + 1 ..];
        }

        while (std.mem.findScalar(u8, remaining, '\n')) |newline| {
            try self.appendPartial(allocator, remaining[0..newline]);
            const trimmed = std.mem.trim(u8, self.partial.items, " \t\r");
            if (trimmed.len > 0) {
                var event = try parseLine(allocator, trimmed);
                errdefer event.deinit(allocator);
                try events.append(allocator, event);
            }
            self.partial.clearRetainingCapacity();
            remaining = remaining[newline + 1 ..];
        }
        try self.appendPartial(allocator, remaining);
    }

    fn appendPartial(self: *Follower, allocator: std.mem.Allocator, bytes: []const u8) !void {
        if (bytes.len > MAX_LEDGER_BYTES - self.partial.items.len) return error.FileTooBig;
        try self.partial.appendSlice(allocator, bytes);
    }
};

fn openLedgerForRead() !std.c.fd_t {
    return try std.posix.openat(std.posix.AT.FDCWD, ledgerPath(), .{ .ACCMODE = .RDONLY }, 0);
}

fn statIdentity(fd: std.c.fd_t) !FileIdentity {
    if (builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        while (true) {
            var stat = std.mem.zeroes(linux.Statx);
            const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true, .SIZE = true }, &stat);
            switch (linux.errno(result)) {
                .SUCCESS => return .{
                    .device = (@as(u64, stat.dev_major) << 32) | @as(u64, stat.dev_minor),
                    .inode = stat.ino,
                    .size = stat.size,
                },
                .INTR => continue,
                else => return error.StatFailed,
            }
        }
    }
    while (true) {
        var stat: std.c.Stat = undefined;
        const result = std.c.fstat(fd, &stat);
        if (result == 0) return .{ .device = @intCast(stat.dev), .inode = @intCast(stat.ino), .size = @intCast(stat.size) };
        if (std.c.errno(result) != .INTR) return error.StatFailed;
    }
}

fn readFdRange(allocator: std.mem.Allocator, fd: std.c.fd_t, start: u64, end: u64) ![]u8 {
    const length: usize = @intCast(end - start);
    const bytes = try allocator.alloc(u8, length);
    errdefer allocator.free(bytes);
    var read: usize = 0;
    while (read < bytes.len) {
        const count = try preadSome(fd, bytes[read..], start + @as(u64, @intCast(read)));
        if (count == 0) break;
        read += count;
    }
    return if (read == bytes.len) bytes else try allocator.realloc(bytes, read);
}

fn preadSome(fd: std.c.fd_t, bytes: []u8, offset: u64) !usize {
    while (true) {
        const result = std.c.pread(fd, bytes.ptr, bytes.len, @intCast(offset));
        if (result >= 0) return @intCast(result);
        if (std.posix.errno(result) != .INTR) return error.ReadFailed;
    }
}

// ---------------------------------------------------------------------------
// Ref resolution
// ---------------------------------------------------------------------------

/// `head` is the most recent event; `head_back(N)` is N entries before
/// HEAD; `sha_prefix` matches against `facts.contract_sha` and rejects
/// ambiguity.
pub const Ref = union(enum) {
    head: void,
    head_back: usize,
    sha_prefix: []const u8,
};

pub const RefError = error{
    EmptyRef,
    InvalidHeadOffset,
};

/// Borrows the input slice for `sha_prefix`; caller must keep it alive.
pub fn parseRef(text: []const u8) RefError!Ref {
    if (text.len == 0) return error.EmptyRef;
    if (std.mem.eql(u8, text, "HEAD")) return .{ .head = {} };
    if (std.mem.startsWith(u8, text, "HEAD~")) {
        const tail = text["HEAD~".len..];
        if (tail.len == 0) return error.InvalidHeadOffset;
        const n = std.fmt.parseInt(usize, tail, 10) catch return error.InvalidHeadOffset;
        return .{ .head_back = n };
    }
    return .{ .sha_prefix = text };
}

pub const ResolveError = error{
    NoEvents,
    OutOfRange,
    NotFound,
    Ambiguous,
};

/// `events` are ordered oldest-first as returned by `readEvents`.
pub fn resolve(events: []const Event, ref: Ref) ResolveError!usize {
    if (events.len == 0) return error.NoEvents;
    return switch (ref) {
        .head => events.len - 1,
        .head_back => |n| if (n >= events.len) error.OutOfRange else events.len - 1 - n,
        .sha_prefix => |prefix| blk: {
            var match: ?usize = null;
            for (events, 0..) |ev, i| {
                if (std.mem.startsWith(u8, ev.facts.contract_sha, prefix)) {
                    if (match != null) break :blk error.Ambiguous;
                    match = i;
                }
            }
            break :blk match orelse error.NotFound;
        },
    };
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

// Wall clock in unix milliseconds. Mirrors `control_plane.defaultNowSec` but
// includes ms precision so two events appended within the same second still
// sort deterministically.
pub fn defaultNowMs() i64 {
    var ts: std.posix.timespec = undefined;
    switch (std.posix.errno(std.posix.system.clock_gettime(.REALTIME, &ts))) {
        .SUCCESS => {
            const sec_ms: i64 = @as(i64, @intCast(ts.sec)) * 1000;
            const nsec_ms: i64 = @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
            return sec_ms + nsec_ms;
        },
        else => return 0,
    }
}

fn parseLine(allocator: std.mem.Allocator, line: []const u8) !Event {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidLedgerLine;
    const obj = parsed.value.object;

    const ts = json_util.getI64(obj, "ts") orelse return error.InvalidLedgerLine;

    const kind_str = json_util.getString(obj, "kind") orelse return error.InvalidLedgerLine;
    const kind = EventKind.fromString(kind_str) orelse return error.InvalidLedgerLine;

    const handler_path_value = json_util.getString(obj, "handlerPath") orelse return error.InvalidLedgerLine;
    const handler_path = try allocator.dupe(u8, handler_path_value);
    errdefer allocator.free(handler_path);

    var service_name: ?[]const u8 = null;
    errdefer if (service_name) |s| allocator.free(s);
    if (json_util.getString(obj, "serviceName")) |name| {
        service_name = try allocator.dupe(u8, name);
    }

    const facts_value = obj.get("facts") orelse return error.InvalidLedgerLine;
    if (facts_value != .object) return error.InvalidLedgerLine;
    var facts = try review.ReviewFacts.parseJson(allocator, facts_value.object);
    errdefer facts.deinit(allocator);

    return .{
        .ts_unix_ms = ts,
        .kind = kind,
        .handler_path = handler_path,
        .service_name = service_name,
        .facts = facts,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Chdir to a tmp dir for tests that need an isolated `.zttp/` root.
/// Returned slice is the previous cwd; caller frees with the testing
/// allocator and restores via `std.Io.Threaded.chdir`.
pub fn chdirTmpForTest(tmp: *std.testing.TmpDir) ![:0]u8 {
    const old_cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    errdefer testing.allocator.free(old_cwd);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    try std.Io.Threaded.chdir(buf[0..len]);
    return old_cwd;
}

/// Test fixture: a ReviewFacts with one env key and a few proven properties.
/// `with_route` adds a `/healthz` route so callers can build deltas that
/// flip between safe and safe_with_additions.
pub fn buildFactsForTest(
    allocator: std.mem.Allocator,
    sha: []const u8,
    with_route: bool,
) !review.ReviewFacts {
    var routes: []review.Route = undefined;
    if (with_route) {
        routes = try allocator.alloc(review.Route, 1);
        routes[0] = .{ .pattern = try allocator.dupe(u8, "/healthz"), .is_prefix = false };
    } else {
        routes = try allocator.alloc(review.Route, 0);
    }
    return review.ReviewFacts{
        .contract_sha = try allocator.dupe(u8, sha),
        .proof_level = .complete,
        .env_keys = blk: {
            const arr = try allocator.alloc([]const u8, 1);
            arr[0] = try allocator.dupe(u8, "PORT");
            break :blk arr;
        },
        .egress_endpoints = try allocator.alloc([]const u8, 0),
        .cache_namespaces = try allocator.alloc([]const u8, 0),
        .routes = routes,
        .capabilities = try allocator.alloc([]const u8, 0),
        // This fixture is a handler whose security properties were all proven.
        // The defaults read false, so each property is set here.
        .properties = .{
            .results_safe = true,
            .read_only = true,
            .injection_safe = true,
            .state_isolated = true,
            .deterministic = true,
            .no_secret_leakage = true,
            .no_credential_leakage = true,
            .input_validated = true,
            .pii_contained = true,
        },
    };
}

test "appendEvent then readEvents round trips" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var facts = try buildFactsForTest(testing.allocator, "sha-abc123", false);
    defer facts.deinit(testing.allocator);

    try appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &facts,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 1_700_000_000_000,
    });

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(EventKind.deploy, events[0].kind);
    try testing.expectEqual(@as(i64, 1_700_000_000_000), events[0].ts_unix_ms);
    try testing.expectEqualStrings("src/handler.ts", events[0].handler_path);
    try testing.expect(events[0].service_name != null);
    try testing.expectEqualStrings("demo", events[0].service_name.?);
    try testing.expectEqualStrings("sha-abc123", events[0].facts.contract_sha);
    try testing.expectEqual(@as(usize, 1), events[0].facts.env_keys.len);
    try testing.expectEqualStrings("PORT", events[0].facts.env_keys[0]);
    try testing.expect(events[0].facts.properties.results_safe);
    try testing.expect(events[0].facts.properties.read_only);
}

test "appendEvent preserves existing hosted state bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    const hosted_state = "{\"schemaVersion\":1,\"sentinel\":\"keep exactly\"}\n";
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".zttp/deploy-state.json",
        .data = hosted_state,
    });

    var facts = try buildFactsForTest(testing.allocator, "sha-sentinel", false);
    defer facts.deinit(testing.allocator);
    try appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &facts,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 1,
    });

    const after = try tmp.dir.readFileAlloc(
        testing.io,
        ".zttp/deploy-state.json",
        testing.allocator,
        .limited(1024),
    );
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(hosted_state, after);

    const proof_row = try tmp.dir.readFileAlloc(
        testing.io,
        ledgerPath(),
        testing.allocator,
        .limited(4096),
    );
    defer testing.allocator.free(proof_row);
    try testing.expectEqualStrings(
        "{\"ts\":1,\"kind\":\"deploy\",\"handlerPath\":\"src/handler.ts\",\"facts\":{" ++
            "\"contractSha\":\"sha-sentinel\",\"proofLevel\":\"complete\",\"envKeys\":[\"PORT\"]," ++
            "\"egressEndpoints\":[],\"cacheNamespaces\":[],\"envProven\":false,\"egressProven\":false," ++
            "\"cacheProven\":false,\"capabilities\":[],\"routes\":[]," ++
            "\"properties\":{\"retrySafe\":false,\"readOnly\":true,\"deterministic\":true," ++
            "\"injectionSafe\":true,\"idempotent\":false,\"stateIsolated\":true," ++
            "\"noSecretLeakage\":true,\"noCredentialLeakage\":true,\"inputValidated\":true," ++
            "\"piiContained\":true,\"resultsSafe\":true,\"faultCovered\":false}," ++
            "\"declaredSpecs\":[],\"intentAssertionCount\":0,\"intentDynamic\":false," ++
            "\"behaviorPathCount\":0,\"failurePathCount\":0}}\n",
        proof_row,
    );
}

test "readEvents returns empty when ledger is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "appendEvent appends in order across calls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    var f1 = try buildFactsForTest(testing.allocator, "sha-1", false);
    defer f1.deinit(testing.allocator);
    var f2 = try buildFactsForTest(testing.allocator, "sha-2", false);
    defer f2.deinit(testing.allocator);
    var f3 = try buildFactsForTest(testing.allocator, "sha-3", false);
    defer f3.deinit(testing.allocator);

    try appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f1,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 1,
    });
    try appendEvent(testing.allocator, .{
        .kind = .swap,
        .facts = &f2,
        .handler_path = "src/handler.ts",
        .now_unix_ms = 2,
    });
    try appendEvent(testing.allocator, .{
        .kind = .deploy,
        .facts = &f3,
        .handler_path = "src/handler.ts",
        .service_name = "demo",
        .now_unix_ms = 3,
    });

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);

    try testing.expectEqual(@as(usize, 3), events.len);
    try testing.expectEqual(EventKind.deploy, events[0].kind);
    try testing.expectEqual(EventKind.swap, events[1].kind);
    try testing.expectEqual(EventKind.deploy, events[2].kind);
    try testing.expectEqualStrings("sha-1", events[0].facts.contract_sha);
    try testing.expectEqualStrings("sha-3", events[2].facts.contract_sha);
}

test "parseRef accepts HEAD, HEAD~N, sha prefix" {
    try testing.expectEqual(Ref{ .head = {} }, try parseRef("HEAD"));

    const back = try parseRef("HEAD~3");
    try testing.expectEqual(@as(usize, 3), back.head_back);

    const sha = try parseRef("abc123");
    try testing.expectEqualStrings("abc123", sha.sha_prefix);
}

test "parseRef rejects empty and malformed offsets" {
    try testing.expectError(RefError.EmptyRef, parseRef(""));
    try testing.expectError(RefError.InvalidHeadOffset, parseRef("HEAD~"));
    try testing.expectError(RefError.InvalidHeadOffset, parseRef("HEAD~xyz"));
}

test "resolve handles HEAD, HEAD~N, sha prefix" {
    const allocator = testing.allocator;
    var f1 = try buildFactsForTest(allocator, "sha-aaa-1", false);
    defer f1.deinit(allocator);
    var f2 = try buildFactsForTest(allocator, "sha-bbb-2", false);
    defer f2.deinit(allocator);
    var f3 = try buildFactsForTest(allocator, "sha-ccc-3", false);
    defer f3.deinit(allocator);

    const events = [_]Event{
        .{ .ts_unix_ms = 1, .kind = .perf, .handler_path = "h", .service_name = null, .facts = f1 },
        .{ .ts_unix_ms = 2, .kind = .swap, .handler_path = "h", .service_name = null, .facts = f2 },
        .{ .ts_unix_ms = 3, .kind = .deploy, .handler_path = "h", .service_name = null, .facts = f3 },
    };

    try testing.expectEqual(@as(usize, 2), try resolve(&events, .{ .head = {} }));
    try testing.expectEqual(@as(usize, 1), try resolve(&events, .{ .head_back = 1 }));
    try testing.expectEqual(@as(usize, 0), try resolve(&events, .{ .head_back = 2 }));
    try testing.expectError(ResolveError.OutOfRange, resolve(&events, .{ .head_back = 3 }));
    try testing.expectEqual(@as(usize, 1), try resolve(&events, .{ .sha_prefix = "sha-bbb" }));
    try testing.expectError(ResolveError.NotFound, resolve(&events, .{ .sha_prefix = "sha-zzz" }));
    try testing.expectError(ResolveError.Ambiguous, resolve(&events, .{ .sha_prefix = "sha-" }));
}

test "resolve on empty ledger fails with NoEvents" {
    const events = &[_]Event{};
    try testing.expectError(ResolveError.NoEvents, resolve(events, .{ .head = {} }));
}

test "readEvents rejects malformed lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();

    const cases = [_][]const u8{
        "[1,2,3]\n", // root is array, not object
        "{\"kind\":\"deploy\",\"handlerPath\":\"h.ts\",\"facts\":{}}\n", // missing ts
        "{\"ts\":1,\"handlerPath\":\"h.ts\",\"facts\":{}}\n", // missing kind
        "{\"ts\":1,\"kind\":\"unknown-kind\",\"handlerPath\":\"h.ts\",\"facts\":{}}\n", // bad kind
        "{\"ts\":1,\"kind\":\"deploy\",\"facts\":{}}\n", // missing handlerPath
        "{\"ts\":1,\"kind\":\"deploy\",\"handlerPath\":\"h.ts\"}\n", // missing facts
        "{\"ts\":1,\"kind\":\"deploy\",\"handlerPath\":\"h.ts\",\"facts\":\"oops\"}\n", // facts not object
    };

    for (cases) |line| {
        // writeFile uses O_TRUNC, so each iteration starts fresh.
        try zts.file_io.writeFile(testing.allocator, ledgerPath(), line);
        try testing.expectError(error.InvalidLedgerLine, readEvents(testing.allocator));
    }
}

test "equivalence event kind round-trips through string" {
    try testing.expectEqual(EventKind.equivalence, EventKind.fromString("equivalence").?);
    try testing.expectEqualStrings("equivalence", EventKind.equivalence.toString());
}

// Nothing writes the perf and equivalence kinds now. Ledgers on disk still
// hold such rows, and `parseLine` refuses an unknown kind, so both kinds stay
// readable. The reader does not read the payload object in these rows. The two
// rows below are the bytes the old writers produced, not rows built by
// `appendEvent`.
const old_perf_row =
    \\{"ts":1700000002000,"kind":"perf","handlerPath":"handler.ts","facts":{"contractSha":"91b697dc8adcc528386f9f6e70843eeb6522b304491e685b8a5e780cb0a5ba68","proofLevel":"none","envKeys":[],"egressEndpoints":[],"cacheNamespaces":[],"capabilities":[],"routes":[],"properties":{"retrySafe":false,"readOnly":false,"deterministic":true,"injectionSafe":true,"idempotent":false,"stateIsolated":true,"noSecretLeakage":true,"noCredentialLeakage":true,"inputValidated":true,"piiContained":true,"resultsSafe":false,"faultCovered":false},"declaredSpecs":[],"intentAssertionCount":0,"intentDynamic":false,"behaviorPathCount":0,"failurePathCount":0},"perf":{"handlerHash":"91b697dc8adcc528386f9f6e70843eeb6522b304491e685b8a5e780cb0a5ba68","p50Us":2,"p99Us":3,"allocBytes":0,"sampleCount":4096,"sig":"eyJhbGciOiJFZERTQSIsInR5cCI6Inp0dHAtcGVyZitqd3MiLCJraWQiOiIzMDk3ZTJkZWUyY2I0YTM0YjUzODQwY2RiNzA1YWVkNzEwNjdjMzZmNjhkYjBlMGY1NTljM2YzZmEwNDMzMTVmIiwiandrIjp7Imt0eSI6Ik9LUCIsImNydiI6IkVkMjU1MTkiLCJ4IjoiSVZMNDBadDVIU1JGTWtMaFh5NnJiTGZQLW50cVh0TUFsNVlPQnBpQjJ4SSJ9fQ.eyJ2IjoienR0cC1wZXJmLXYxIiwiaGFuZGxlckhhc2giOiI5MWI2OTdkYzhhZGNjNTI4Mzg2ZjlmNmU3MDg0M2VlYjY1MjJiMzA0NDkxZTY4NWI4YTVlNzgwY2IwYTViYTY4IiwicDUwVXMiOjIsInA5OVVzIjozLCJhbGxvY0J5dGVzIjowLCJzYW1wbGVDb3VudCI6NDA5Niwic2lnbmVkQXQiOjE3MDAwMDAwMDJ9.3pdG3LPmo6Uh7fFU5GC26J_l0v6HSSIRRx8TbJJPOpKk7Tdurd1CBGRa2BZo-eC4JBGOqoBcWD3k0C8p4APnBQ"}}
;

const old_equivalence_row =
    \\{"ts":1700000003000,"kind":"equivalence","handlerPath":"handler.ts","facts":{"contractSha":"d110210a2a5bf2eecc5ea09a01258cddae408c663986d87f2ba7ffc990982b24","proofLevel":"none","envKeys":[],"egressEndpoints":[],"cacheNamespaces":[],"capabilities":[],"routes":[],"properties":{"retrySafe":false,"readOnly":false,"deterministic":true,"injectionSafe":true,"idempotent":false,"stateIsolated":true,"noSecretLeakage":true,"noCredentialLeakage":true,"inputValidated":true,"piiContained":true,"resultsSafe":false,"faultCovered":false},"declaredSpecs":[],"intentAssertionCount":0,"intentDynamic":false,"behaviorPathCount":0,"failurePathCount":0},"equivalence":{"beforeContractHash":"d110210a2a5bf2eecc5ea09a01258cddae408c663986d87f2ba7ffc990982b24","afterContractHash":"d110210a2a5bf2eecc5ea09a01258cddae408c663986d87f2ba7ffc990982b24","classification":"equivalent","lawsFired":[],"behaviorDiff":{"preserved":1,"responseChanged":0,"added":0,"removed":0},"claimScope":"pure","sig":"eyJhbGciOiJFZERTQSIsInR5cCI6Inp0dHAtZXF1aXZhbGVuY2UrandzIn0.enR0cC1lcXVpdmFsZW5jZS12MQpkMTEwMjEwYTJhNWJmMmVlY2M1ZWEwOWEwMTI1OGNkZGFlNDA4YzY2Mzk4NmQ4N2YyYmE3ZmZjOTkwOTgyYjI0CmQxMTAyMTBhMmE1YmYyZWVjYzVlYTA5YTAxMjU4Y2RkYWU0MDhjNjYzOTg2ZDg3ZjJiYTdmZmM5OTA5ODJiMjQKZXF1aXZhbGVudApwdXJlCjEKMAowCjA.uyIK6MazyH96t8-7z-N6HanREgdUfcAwZY8JtBQyaEAupdOWkUG5KVfulL0iXnG6_2CZVzYCApv7TC24ERU2Bg"}}
;

fn appendBytesForTest(bytes: []const u8) !void {
    const fd = try zts.file_io.openAppend(testing.allocator, ledgerPath());
    defer std.Io.Threaded.closeFd(fd);
    var written: usize = 0;
    while (written < bytes.len) {
        const result = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (result < 0) {
            if (std.posix.errno(result) == .INTR) continue;
            return error.WriteFailure;
        }
        if (result == 0) return error.WriteFailure;
        written += @intCast(result);
    }
}

test "follower emits an initial EOF row once and waits for split appends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_perf_row);

    var follower = Follower{};
    defer follower.deinit(testing.allocator);

    var initial = try follower.poll(testing.allocator);
    defer initial.deinit(testing.allocator);
    try testing.expect(!initial.reset);
    try testing.expectEqual(@as(usize, 1), initial.events.items.len);
    try testing.expectEqual(EventKind.perf, initial.events.items[0].kind);

    try appendBytesForTest("\n");
    var delimiter = try follower.poll(testing.allocator);
    defer delimiter.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), delimiter.events.items.len);

    const split = old_equivalence_row.len / 2;
    try appendBytesForTest(old_equivalence_row[0..split]);
    var partial = try follower.poll(testing.allocator);
    defer partial.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), partial.events.items.len);

    try appendBytesForTest(old_equivalence_row[split..]);
    var still_partial = try follower.poll(testing.allocator);
    defer still_partial.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), still_partial.events.items.len);

    try appendBytesForTest("\n");
    var complete = try follower.poll(testing.allocator);
    defer complete.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), complete.events.items.len);
    try testing.expectEqual(EventKind.equivalence, complete.events.items[0].kind);
}

test "follower waits for the delimiter of an incomplete initial row" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    const split = old_perf_row.len / 2;
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_perf_row[0..split]);

    var follower = Follower{};
    defer follower.deinit(testing.allocator);
    var initial = try follower.poll(testing.allocator);
    defer initial.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), initial.events.items.len);

    try appendBytesForTest(old_perf_row[split..]);
    var incomplete = try follower.poll(testing.allocator);
    defer incomplete.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), incomplete.events.items.len);

    try appendBytesForTest("\n");
    var complete = try follower.poll(testing.allocator);
    defer complete.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), complete.events.items.len);
    try testing.expectEqual(EventKind.perf, complete.events.items[0].kind);
}

test "follower resets on replacement and observed truncation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_perf_row ++ "\n");

    var follower = Follower{};
    defer follower.deinit(testing.allocator);
    var initial = try follower.poll(testing.allocator);
    defer initial.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), initial.events.items.len);

    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_equivalence_row ++ "\n");
    var replacement = try follower.poll(testing.allocator);
    defer replacement.deinit(testing.allocator);
    try testing.expect(replacement.reset);
    try testing.expectEqual(@as(usize, 1), replacement.events.items.len);
    try testing.expectEqual(EventKind.equivalence, replacement.events.items[0].kind);

    const fd = try zts.file_io.openAppend(testing.allocator, ledgerPath());
    try testing.expectEqual(@as(c_int, 0), std.c.ftruncate(fd, 0));
    std.Io.Threaded.closeFd(fd);

    var truncation = try follower.poll(testing.allocator);
    defer truncation.deinit(testing.allocator);
    try testing.expect(truncation.reset);
    try testing.expectEqual(@as(usize, 0), truncation.events.items.len);

    try appendBytesForTest(old_perf_row ++ "\n");
    var appended = try follower.poll(testing.allocator);
    defer appended.deinit(testing.allocator);
    try testing.expect(!appended.reset);
    try testing.expectEqual(@as(usize, 1), appended.events.items.len);
    try testing.expectEqual(EventKind.perf, appended.events.items[0].kind);
}

test "follower rejects a fully delimited malformed append" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_perf_row ++ "\n");

    var follower = Follower{};
    defer follower.deinit(testing.allocator);
    var initial = try follower.poll(testing.allocator);
    defer initial.deinit(testing.allocator);

    try appendBytesForTest("[1,2,3]\n");
    try testing.expectError(error.InvalidLedgerLine, follower.poll(testing.allocator));
}

test "an old kind=perf row still loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_perf_row ++ "\n");

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(EventKind.perf, events[0].kind);
    try testing.expectEqual(@as(i64, 1_700_000_002_000), events[0].ts_unix_ms);
    try testing.expectEqualStrings("handler.ts", events[0].handler_path);
    try testing.expectEqualStrings(
        "91b697dc8adcc528386f9f6e70843eeb6522b304491e685b8a5e780cb0a5ba68",
        events[0].facts.contract_sha,
    );
}

test "an old kind=equivalence row still loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), old_equivalence_row ++ "\n");

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(EventKind.equivalence, events[0].kind);
    try testing.expectEqual(@as(i64, 1_700_000_003_000), events[0].ts_unix_ms);
    try testing.expectEqualStrings("handler.ts", events[0].handler_path);
}

test "an old kind=perf row with a payload that is not an object still loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try chdirTmpForTest(&tmp);
    defer testing.allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try ensureLedgerDir();
    const row_prefix = comptime old_perf_row[0..(std.mem.find(u8, old_perf_row, ",\"perf\":") orelse unreachable)];
    try zts.file_io.writeFile(testing.allocator, ledgerPath(), row_prefix ++ ",\"perf\":\"not-an-object\"}\n");

    const events = try readEvents(testing.allocator);
    defer freeEvents(testing.allocator, events);

    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(EventKind.perf, events[0].kind);
    try testing.expectEqualStrings("handler.ts", events[0].handler_path);
}
