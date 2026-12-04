//! `zttp auth` stores cloud-provider API keys for `zttp expert`
//! without requiring shell exports.
//!
//! Storage: `~/.zttp/providers.json`, 0600. Sibling to `~/.zttp/credentials`
//! used by the hosted-cloud deploy path; keeping the two files orthogonal
//! avoids accidentally coupling provider auth to deferred-cloud-auth state.
//!
//! The `injectStoredProvidersIntoEnv` helper is called by `dev_cli.zig` before
//! expert dispatch. Shell-set variables always win; the file only fills gaps.

const std = @import("std");
const writeAllFd = @import("posix_util.zig").writeAllFd;
const builtin = @import("builtin");
const project_config = @import("project_config");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const providers_file_name = "providers.json";
const missing_home_message = "zttp auth cannot find ~/.zttp because HOME is unset, empty, or not an absolute path. Set HOME to your home directory and retry.\n";

/// Providers we know how to store and inject. Add new entries here when a
/// new provider lands in `packages/pi/src/providers/`.
const Provider = struct {
    name: []const u8,
    env_var: [:0]const u8,
    label: []const u8,
};

const providers = [_]Provider{
    .{ .name = "deepseek", .env_var = "DEEPSEEK_API_KEY", .label = "deepseek" },
};

fn providerByLabel(label: []const u8) ?Provider {
    for (providers) |p| {
        if (std.mem.eql(u8, p.label, label)) return p;
    }
    return null;
}

/// Providers that were removed. A key stored for one of them stays in
/// `~/.zttp/providers.json` until revoked, so `zttp auth revoke` still accepts
/// these labels and removes the stored entry. `zttp auth revoke` is the only
/// reader.
const retired_providers = [_]struct { label: []const u8, name: []const u8 }{
    .{ .label = "claude", .name = "anthropic" },
    .{ .label = "openai", .name = "openai" },
};

fn retiredByLabel(label: []const u8) ?Provider {
    for (retired_providers) |p| {
        if (std.mem.eql(u8, p.label, label)) return .{ .name = p.name, .env_var = "", .label = p.label };
    }
    return null;
}

pub fn authCommand(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    if (argv.len == 0 or
        std.mem.eql(u8, argv[0], "--help") or
        std.mem.eql(u8, argv[0], "-h") or
        std.mem.eql(u8, argv[0], "help"))
    {
        try printAuthHelp();
        return;
    }

    const sub = argv[0];
    if (std.mem.eql(u8, sub, "deepseek")) {
        try authProviderSet(allocator, providerByLabel("deepseek").?, argv[1..]);
        return;
    }
    if (std.mem.eql(u8, sub, "status")) {
        try authStatus(allocator);
        return;
    }
    if (std.mem.eql(u8, sub, "revoke")) {
        if (argv.len < 2) {
            std.debug.print("zttp auth revoke requires a provider label, e.g. `zttp auth revoke deepseek`.\n", .{});
            return error.InvalidArgument;
        }
        const provider = providerByLabel(argv[1]) orelse retiredByLabel(argv[1]) orelse {
            std.debug.print("Unknown provider: {s}. Known: deepseek.\n", .{argv[1]});
            return error.InvalidArgument;
        };
        try authRevoke(allocator, provider);
        return;
    }

    std.debug.print("Unknown auth subcommand: {s}\n\n", .{sub});
    try printAuthHelp();
    return error.InvalidArgument;
}

pub fn printAuthHelp() !void {
    const help =
        \\zttp auth - store cloud-provider API keys for expert
        \\
        \\Usage:
        \\  zttp auth deepseek            Prompt for a DeepSeek API key and store it
        \\  zttp auth status              Show which providers are configured
        \\  zttp auth revoke <provider>   Remove a stored key (deepseek; claude and openai remove
        \\                                 keys stored before those providers were removed)
        \\
        \\DeepSeek is the bare-launch default. The local LFM provider needs no key
        \\when selected with `--provider local`.
        \\
        \\Storage: ~/.zttp/providers.json (mode 0600).
        \\
        \\The CLI injects a stored key into DEEPSEEK_API_KEY at the start of `zttp expert`.
        \\Shell-set variables always win; the stored value only fills gaps.
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

fn authProviderSet(
    allocator: std.mem.Allocator,
    provider: Provider,
    argv: []const []const u8,
) !void {
    _ = argv;
    if (!stdinIsTty()) {
        std.debug.print(
            "zttp auth {s} needs an interactive terminal to prompt for the key.\n" ++
                "Run it from a real shell, or set {s} directly in your environment.\n",
            .{ provider.label, provider.env_var },
        );
        return error.NotATty;
    }
    // Refuse before the prompt: do not ask for a secret that cannot be saved.
    if (project_config.homeDir() == null) {
        std.debug.print("{s}", .{missing_home_message});
        return error.HomeNotSet;
    }

    std.debug.print(
        "Paste your {s} API key (input hidden), then press Enter.\nKey: ",
        .{provider.label},
    );

    const key = readSecretLine(allocator) catch |err| {
        std.debug.print("\nFailed to read key: {}\n", .{err});
        return err;
    };
    defer {
        std.crypto.secureZero(u8, key);
        allocator.free(key);
    }
    std.debug.print("\n", .{});

    if (key.len == 0) {
        std.debug.print("No key entered. Nothing saved.\n", .{});
        return error.EmptyKey;
    }
    if (!looksLikeApiKey(provider, key)) {
        std.debug.print(
            "That does not look like a {s} key (expected at least 20 characters).\n" ++
                "Nothing saved. Re-run `zttp auth {s}` and try again.\n",
            .{ provider.label, provider.label },
        );
        return error.InvalidKey;
    }

    var store = try Store.load(allocator);
    defer store.deinit();

    try store.set(provider.name, key);
    try store.save();

    std.debug.print(
        "Saved {s} key for {s}.\n" ++
            "Run `zttp expert --provider {s}` to start (the key is checked on the first request).\n",
        .{ provider.label, provider.name, provider.label },
    );
}

fn authStatus(allocator: std.mem.Allocator) !void {
    var store = try Store.load(allocator);
    defer store.deinit();

    std.debug.print("Provider keys:\n", .{});
    for (providers) |p| {
        const file_value = store.get(p.name);
        const env_value = project_config.envNonBlank(p.env_var);

        const source: []const u8 = if (env_value != null)
            "shell"
        else if (file_value != null)
            "file"
        else
            "none";

        const visible_value = env_value orelse file_value;

        if (visible_value) |v| {
            const masked = maskKey(v);
            std.debug.print(
                "  {s:<8} {s:<6} {s}\n",
                .{ p.label, source, masked },
            );
        } else {
            std.debug.print(
                "  {s:<8} {s:<6} (run `zttp auth {s}`)\n",
                .{ p.label, source, p.label },
            );
        }
    }
    std.debug.print("\nFile: ~/.zttp/providers.json\n", .{});
}

fn authRevoke(allocator: std.mem.Allocator, provider: Provider) !void {
    var store = try Store.load(allocator);
    defer store.deinit();

    if (!store.has(provider.name)) {
        std.debug.print("No stored {s} key. Nothing to revoke.\n", .{provider.label});
        return;
    }
    try store.remove(provider.name);
    try store.save();
    std.debug.print("Removed stored {s} key.\n", .{provider.label});
}

/// Read `~/.zttp/providers.json` and set the env var for each known
/// provider, but only when the shell has not already exported a non-blank
/// value for it. Silently no-ops when the file is missing or unreadable;
/// the existing expert fail-fast path will produce a clear setup message
/// in that case. dev_cli.zig calls this before dispatching `dev`, `serve`,
/// or `expert`.
pub fn injectStoredProvidersIntoEnv(allocator: std.mem.Allocator) void {
    var store = Store.load(allocator) catch return;
    defer store.deinit();

    for (providers) |p| {
        const file_value = store.get(p.name) orelse continue;
        if (project_config.envNonBlank(p.env_var) != null) continue;

        const value_z = allocator.dupeSentinel(u8, file_value, 0) catch continue;
        defer {
            std.crypto.secureZero(u8, value_z);
            allocator.free(value_z);
        }
        _ = setenv(p.env_var, value_z.ptr, 1);
    }
}

// ---------------------------------------------------------------------------
// Storage: ~/.zttp/providers.json
// ---------------------------------------------------------------------------
//
// In-memory shape is a flat list of (provider_name, api_key) pairs. The
// JSON file format is `{ "<provider>": { "api_key": "..." } }`, kept
// hand-rolled instead of leaning on std.json.ObjectMap so the unmanaged
// ArrayHashMap API doesn't have to be threaded through every mutation.

const Entry = struct {
    name: []u8,
    api_key: []u8,
};

const Store = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry),

    fn load(allocator: std.mem.Allocator) !Store {
        var store: Store = .{ .allocator = allocator, .entries = .empty };
        errdefer store.deinit();

        const bytes = readProvidersFile(allocator) catch |err| switch (err) {
            error.FileNotFound, error.HomeNotSet => return store,
            error.ProvidersPermissionsTooOpen => {
                std.log.warn("ignoring ~/.zttp/providers.json: permissions are too open (must be 0600); run `zttp auth` to rewrite it", .{});
                return store;
            },
            else => return err,
        };
        defer {
            std.crypto.secureZero(u8, bytes);
            allocator.free(bytes);
        }

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
            // A corrupt file should not poison `zttp dev`. Treat it as empty
            // so injection silently no-ops; the user can re-run `auth deepseek`
            // to rewrite it.
            return store;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return store;

        var it = parsed.value.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            const inner = kv.value_ptr.object;
            const key_value = inner.get("api_key") orelse continue;
            if (key_value != .string) continue;
            const trimmed = std.mem.trim(u8, key_value.string, " \t\r\n");
            if (trimmed.len == 0) continue;

            try store.setOwned(kv.key_ptr.*, trimmed);
        }
        return store;
    }

    fn deinit(self: *Store) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
            std.crypto.secureZero(u8, entry.api_key);
            self.allocator.free(entry.api_key);
        }
        self.entries.deinit(self.allocator);
    }

    fn has(self: *const Store, provider_name: []const u8) bool {
        return self.findIndex(provider_name) != null;
    }

    fn get(self: *const Store, provider_name: []const u8) ?[]const u8 {
        const idx = self.findIndex(provider_name) orelse return null;
        return self.entries.items[idx].api_key;
    }

    fn findIndex(self: *const Store, provider_name: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.name, provider_name)) return i;
        }
        return null;
    }

    fn set(self: *Store, provider_name: []const u8, api_key: []const u8) !void {
        try self.setOwned(provider_name, api_key);
    }

    fn setOwned(self: *Store, provider_name: []const u8, api_key: []const u8) !void {
        if (self.findIndex(provider_name)) |idx| {
            const new_key = try self.allocator.dupe(u8, api_key);
            std.crypto.secureZero(u8, self.entries.items[idx].api_key);
            self.allocator.free(self.entries.items[idx].api_key);
            self.entries.items[idx].api_key = new_key;
            return;
        }
        const name_copy = try self.allocator.dupe(u8, provider_name);
        errdefer self.allocator.free(name_copy);
        const key_copy = try self.allocator.dupe(u8, api_key);
        errdefer {
            std.crypto.secureZero(u8, key_copy);
            self.allocator.free(key_copy);
        }
        try self.entries.append(self.allocator, .{ .name = name_copy, .api_key = key_copy });
    }

    fn remove(self: *Store, provider_name: []const u8) !void {
        const idx = self.findIndex(provider_name) orelse return;
        const removed = self.entries.orderedRemove(idx);
        self.allocator.free(removed.name);
        std.crypto.secureZero(u8, removed.api_key);
        self.allocator.free(removed.api_key);
    }

    fn save(self: *Store) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer {
            std.crypto.secureZero(u8, aw.writer.buffer);
            aw.deinit();
        }
        var json: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        for (self.entries.items) |entry| {
            try json.objectField(entry.name);
            try json.beginObject();
            try json.objectField("api_key");
            try json.write(entry.api_key);
            try json.endObject();
        }
        try json.endObject();
        try aw.writer.writeAll("\n");

        try writeProvidersFile(self.allocator, aw.writer.buffered());
    }
};

fn providersFilePath(allocator: std.mem.Allocator) ![]u8 {
    return project_config.zttpHomePath(allocator, providers_file_name);
}

const max_providers_bytes: usize = 64 * 1024;

fn readProvidersFile(allocator: std.mem.Allocator) ![]u8 {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    const path = try providersFilePath(allocator);
    defer allocator.free(path);

    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    // Refuse a group/world-accessible credential file: do not inject API keys
    // from a file looser than 0600. The write path always tightens to 0600;
    // this guards against another tool having created it with loose bits.
    // Mirrors the attest keypair loader's permission check.
    const st = file.stat(io) catch return error.ProvidersStatFailed;
    if (st.permissions.toMode() & 0o077 != 0) return error.ProvidersPermissionsTooOpen;
    if (st.size > max_providers_bytes) return error.ProvidersFileTooLarge;

    var buf: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var reader = file.reader(io, &buf);
    return try reader.interface.allocRemaining(allocator, .limited(max_providers_bytes));
}

fn writeProvidersFile(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();

    const file_path = try providersFilePath(allocator);
    defer allocator.free(file_path);
    const dir_path = std.fs.path.dirname(file_path) orelse return error.HomeNotSet;
    std.Io.Dir.createDirAbsolute(io, dir_path, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // Write-then-rename for atomicity using a unique exclusive temp file so
    // concurrent writers cannot collide and pre-existing symlinks are refused.
    var tmp_z: [:0]u8 = undefined;
    var fd: std.posix.fd_t = undefined;
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
        const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
        const candidate = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp.{s}", .{ file_path, suffix }, 0);
        fd = std.posix.openatZ(
            std.posix.AT.FDCWD,
            candidate,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
            0o600,
        ) catch |err| {
            allocator.free(candidate);
            if (err == error.PathAlreadyExists and attempt < 8) continue;
            return err;
        };
        tmp_z = candidate;
        break;
    }
    defer allocator.free(tmp_z);

    var write_ok = false;
    var fd_open = true;
    defer {
        if (fd_open) std.Io.Threaded.closeFd(fd);
        if (!write_ok) _ = std.c.unlink(tmp_z);
    }

    try writeAllFd(fd, bytes);

    // Tighten permissions before rename so the final path is never
    // readable at a looser mode.
    if (std.c.fchmod(fd, 0o600) != 0) return error.WriteFailed;
    std.Io.Threaded.closeFd(fd);
    fd_open = false;

    const file_z = try allocator.dupeSentinel(u8, file_path, 0);
    defer allocator.free(file_z);
    if (std.c.rename(tmp_z, file_z) != 0) {
        return error.WriteFailed;
    }
    write_ok = true;
}

// ---------------------------------------------------------------------------
// Helpers: env, TTY input, masking
// ---------------------------------------------------------------------------

fn stdinIsTty() bool {
    return switch (builtin.target.os.tag) {
        .windows => false,
        else => std.posix.system.isatty(std.posix.STDIN_FILENO) != 0,
    };
}

fn readSecretLine(allocator: std.mem.Allocator) ![]u8 {
    if (builtin.target.os.tag == .windows) return error.PromptUnsupported;

    const original = try std.posix.tcgetattr(std.posix.STDIN_FILENO);
    var hidden = original;
    hidden.lflag.ECHO = false;
    try std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, hidden);
    defer std.posix.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, original) catch {};

    var buf: std.ArrayList(u8) = .empty;
    errdefer {
        std.crypto.secureZero(u8, buf.items);
        buf.deinit(allocator);
    }

    var byte: [1]u8 = undefined;
    defer std.crypto.secureZero(u8, &byte);
    while (true) {
        const n = std.posix.read(std.posix.STDIN_FILENO, &byte) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) break;
        if (byte[0] == '\n' or byte[0] == '\r') break;
        try buf.append(allocator, byte[0]);
    }

    const raw = try buf.toOwnedSlice(allocator);
    errdefer {
        std.crypto.secureZero(u8, raw);
        allocator.free(raw);
    }
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == raw.len) return raw;
    const start: usize = @intFromPtr(trimmed.ptr) - @intFromPtr(raw.ptr);
    if (start > 0) std.mem.copyForwards(u8, raw[0..trimmed.len], raw[start..][0..trimmed.len]);
    return allocator.realloc(raw, trimmed.len);
}

fn looksLikeApiKey(provider: Provider, key: []const u8) bool {
    _ = provider;
    return key.len >= 20;
}

fn maskKey(key: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    @memset(&out, ' ');
    const visible_tail = 4;
    const prefix_len: usize = if (std.mem.startsWith(u8, key, "sk-")) 3 else 0;

    var i: usize = 0;
    if (prefix_len > 0 and i + prefix_len < out.len) {
        @memcpy(out[i..][0..prefix_len], key[0..prefix_len]);
        i += prefix_len;
    }
    const tail_start: usize = if (key.len > visible_tail) key.len - visible_tail else 0;
    // Three dots between prefix and tail, then the last 4 chars.
    if (i + 3 < out.len) {
        out[i] = '.';
        out[i + 1] = '.';
        out[i + 2] = '.';
        i += 3;
    }
    const tail_len = key.len - tail_start;
    if (i + tail_len <= out.len) {
        @memcpy(out[i..][0..tail_len], key[tail_start..]);
        i += tail_len;
    }
    // Pad the remainder so the printer sees a fixed-width slice.
    while (i < out.len) : (i += 1) out[i] = ' ';
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "looksLikeApiKey: only checks length" {
    const deepseek = providerByLabel("deepseek").?;
    try std.testing.expect(!looksLikeApiKey(deepseek, "short"));
    try std.testing.expect(looksLikeApiKey(deepseek, "anything-longer-than-twenty-chars"));
}

test "retired provider labels stay revocable" {
    try std.testing.expect(providerByLabel("claude") == null);
    try std.testing.expect(providerByLabel("openai") == null);
    try std.testing.expectEqualStrings("anthropic", retiredByLabel("claude").?.name);
    try std.testing.expectEqualStrings("openai", retiredByLabel("openai").?.name);
    try std.testing.expect(retiredByLabel("deepseek") == null);
}

test "maskKey: redacts the middle, keeps prefix + tail" {
    const masked = maskKey("sk-1234567890abcd");
    const trimmed = std.mem.trim(u8, masked[0..], " ");
    try std.testing.expectEqualStrings("sk-...abcd", trimmed);
}

test "Store: set/get/has/remove round-trip in memory" {
    const allocator = std.testing.allocator;
    var store: Store = .{ .allocator = allocator, .entries = .empty };
    defer store.deinit();

    try std.testing.expect(!store.has("deepseek"));
    try store.set("deepseek", "sk-fixture-key");
    try std.testing.expect(store.has("deepseek"));
    try std.testing.expectEqualStrings("sk-fixture-key", store.get("deepseek").?);

    try store.remove("deepseek");
    try std.testing.expect(!store.has("deepseek"));
}

var home_before_tests: [std.fs.max_path_bytes]u8 = undefined;
var home_before_tests_len: usize = 0;

test "record HOME before the tests that change it" {
    const home = std.mem.sliceTo(std.c.getenv("HOME") orelse return error.SkipZigTest, 0);
    @memcpy(home_before_tests[0..home.len], home);
    home_before_tests_len = home.len;
}

test "Store: save then load roundtrip via tmp HOME" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_z = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(home_z);

    var home = try project_config.EnvOverride.set(allocator, "HOME", home_z);
    defer home.restore(allocator);

    {
        var store = try Store.load(allocator);
        defer store.deinit();
        try store.set("deepseek", "sk-roundtrip-test-value");
        try store.save();
    }

    var loaded = try Store.load(allocator);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("sk-roundtrip-test-value", loaded.get("deepseek").?);
}

test "writeProvidersFile re-tightens a pre-existing loose 0644 file to 0600" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_z = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(home_z);

    var home = try project_config.EnvOverride.set(allocator, "HOME", home_z);
    defer home.restore(allocator);

    // First write creates the file at 0600.
    try writeProvidersFile(allocator, "{}");

    // Simulate a pre-existing world/group-readable file: loosen it to 0644.
    // O_CREAT will not re-tighten this on the next rewrite, so the explicit
    // setPermissions in writeProvidersFile is the only thing that can.
    const path = try providersFilePath(allocator);
    defer allocator.free(path);
    {
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        @memcpy(pbuf[0..path.len], path);
        pbuf[path.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&pbuf);
        try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(path_z, 0o644));
    }

    // Rewrite the existing loose file.
    try writeProvidersFile(allocator, "{}");

    // The rewrite must land back at 0600 despite the pre-existing 0644.
    const stat = try tmp.dir.statFile(std.testing.io, ".zttp/providers.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "readProvidersFile rejects files larger than 64 KiB" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_z = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(home_z);

    var home = try project_config.EnvOverride.set(allocator, "HOME", home_z);
    defer home.restore(allocator);

    const oversized = try allocator.alloc(u8, max_providers_bytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, ' ');
    try writeProvidersFile(allocator, oversized);

    try std.testing.expectError(error.ProvidersFileTooLarge, readProvidersFile(allocator));
}

const stored_key_file = "{\"deepseek\":{\"api_key\":\"sk-stored-in-the-working-directory\"}}\n";

test "an empty HOME leaves a providers file in the current directory untouched" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const work_z = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(work_z);
    try tmp.dir.createDirPath(std.testing.io, ".zttp");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zttp/providers.json", .data = stored_key_file });
    const file_z = try std.fmt.allocPrintSentinel(allocator, "{s}/.zttp/providers.json", .{work_z}, 0);
    defer allocator.free(file_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(file_z, 0o600));

    var original_cwd: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(std.c.getcwd(&original_cwd, original_cwd.len) != null);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chdir(work_z));
    defer _ = std.c.chdir(@ptrCast(&original_cwd));

    var home = try project_config.EnvOverride.set(allocator, "HOME", "");
    defer home.restore(allocator);

    try authCommand(allocator, &.{ "revoke", "deepseek" });

    const after = try tmp.dir.readFileAlloc(std.testing.io, ".zttp/providers.json", allocator, .limited(4096));
    defer allocator.free(after);
    try std.testing.expectEqualStrings(stored_key_file, after);
}

test "an empty HOME refuses to save the provider file in the current directory" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const work_z = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(work_z);

    var original_cwd: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(std.c.getcwd(&original_cwd, original_cwd.len) != null);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chdir(work_z));
    defer _ = std.c.chdir(@ptrCast(&original_cwd));

    var home = try project_config.EnvOverride.set(allocator, "HOME", "");
    defer home.restore(allocator);

    var store: Store = .{ .allocator = allocator, .entries = .empty };
    defer store.deinit();
    try store.set("deepseek", "sk-would-be-written-to-cwd");
    try std.testing.expectError(error.HomeNotSet, store.save());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, ".zttp", .{}));
}

test "the tests that change HOME leave it as it was" {
    // Declared after every test of this file that sets HOME. `setenv` can reuse
    // the storage of an earlier `setenv`, so a pointer saved from `getenv`
    // can read the new value when the test restores it.
    if (home_before_tests_len == 0) return error.SkipZigTest;
    const home = std.mem.sliceTo(std.c.getenv("HOME") orelse return error.TestUnexpectedResult, 0);
    try std.testing.expectEqualStrings(home_before_tests[0..home_before_tests_len], home);
}
