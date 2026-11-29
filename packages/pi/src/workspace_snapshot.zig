//! Immutable proof snapshot and conservative proof read set.
//!
//! The compiler still uses filesystem-backed readers. We therefore capture
//! every source and configuration input under the selected project once, bind
//! those exact bytes into a read set, and materialize baseline and aggregate
//! candidate trees from the same capture. No live source file is changed.

const std = @import("std");
const zts = @import("zts");
const project_config = @import("project_config");
const change_set = @import("change_set.zig");
const common = @import("tools/common.zig");
const zts_cli = @import("zts_cli");

pub const max_read_entries: usize = 4096;
pub const max_read_file_bytes: usize = 32 * 1024 * 1024;
pub const max_read_set_bytes: usize = 128 * 1024 * 1024;
var scratch_counter = std.atomic.Value(u64).init(0);
const scratch_attempts: usize = 16;

pub const ReadState = union(enum) {
    absent,
    present: []u8,

    pub fn bytes(self: ReadState) ?[]const u8 {
        return switch (self) {
            .absent => null,
            .present => |value| value,
        };
    }

    fn deinit(self: *ReadState, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .absent => {},
            .present => |value| allocator.free(value),
        }
        self.* = .absent;
    }
};

/// How the proof read an entry. A `sqlite_schema` entry holds the SQL text of
/// a database schema and never its rows: the proof only prepares statements,
/// and a prepare depends on the schema alone.
pub const ReadKind = enum { file, sqlite_schema };

const sqlite_header = "SQLite format 3\x00";

pub const ReadEntry = struct {
    absolute_path: []u8,
    relative_path: []u8,
    state: ReadState,
    sha256: [32]u8,
    kind: ReadKind = .file,

    fn deinit(self: *ReadEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.absolute_path);
        allocator.free(self.relative_path);
        self.state.deinit(allocator);
        self.* = undefined;
    }
};

pub const Materialized = struct {
    allocator: std.mem.Allocator,
    scratch_name: []u8,
    root: []u8,

    pub fn deinit(self: *Materialized) void {
        var io_backend = std.Io.Threaded.init(self.allocator, .{ .environ = .empty });
        defer io_backend.deinit();
        if (std.Io.Dir.openDirAbsolute(io_backend.io(), "/tmp", .{})) |tmp_dir_value| {
            var tmp_dir = tmp_dir_value;
            defer tmp_dir.close(io_backend.io());
            tmp_dir.deleteTree(io_backend.io(), self.scratch_name) catch {};
        } else |_| {}
        self.allocator.free(self.scratch_name);
        self.allocator.free(self.root);
        self.* = undefined;
    }

    pub fn pathFor(self: *const Materialized, allocator: std.mem.Allocator, relative_path: []const u8) ![]u8 {
        return std.fs.path.resolve(allocator, &.{ self.root, relative_path });
    }
};

/// Create a scratch directory no other proof owns. A name that already exists
/// is never reused: a stale or hostile directory would feed old bytes to the
/// proof. Retries with the next sequence number, up to a bound.
fn createScratchDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    tmp_dir: std.Io.Dir,
    sec: u64,
    nsec: u64,
) ![]u8 {
    for (0..scratch_attempts) |_| {
        const sequence = scratch_counter.fetchAdd(1, .seq_cst);
        const name = try allocator.print("zttp-proof-{d}-{d}-{d}", .{ sec, nsec, sequence });
        errdefer allocator.free(name);
        tmp_dir.createDir(io, name, @fromBackingInt(@intCast(0o700))) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(name);
                continue;
            },
            else => return err,
        };
        return name;
    }
    return error.ScratchDirectoryExhausted;
}

pub const Snapshot = struct {
    project_root: []u8,
    entries: []ReadEntry,

    pub fn capture(allocator: std.mem.Allocator, prepared: *const change_set.PreparedChangeSet) !Snapshot {
        var entries: std.ArrayList(ReadEntry) = .empty;
        errdefer {
            for (entries.items) |*entry| entry.deinit(allocator);
            entries.deinit(allocator);
        }
        var total_bytes: usize = 0;
        var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
        defer io_backend.deinit();
        try collectInputs(
            allocator,
            io_backend.io(),
            prepared.project_root,
            prepared.project_root,
            &entries,
            &total_bytes,
        );

        for (prepared.changes) |change| {
            // The walk skips excluded directory names, so it does not record a
            // target below one. Such a target is read here, present or absent.
            if (!containsAbsolute(entries.items, change.resolved_path)) try captureNamedPath(
                allocator,
                io_backend.io(),
                &entries,
                prepared.project_root,
                change.resolved_path,
                &total_bytes,
            );
            // An edit that landed after `change_set.prepare` read the baseline
            // would be overwritten by the commit. The check uses the bytes that
            // the snapshot recorded, so an edit cannot pass it by being undone
            // and redone around a second read.
            const recorded = findAbsolute(entries.items, change.resolved_path) orelse return error.ProofReadSetChanged;
            if (!std.mem.eql(u8, &recorded.sha256, &change.baseline_sha256)) return error.ProofReadSetChanged;
            try captureDiscoveryAbsences(allocator, &entries, prepared.project_root, change.resolved_path);
        }
        try captureNamedAbsence(allocator, &entries, prepared.project_root, "zttp.json");
        try captureConfiguredInputs(
            allocator,
            io_backend.io(),
            &entries,
            prepared.project_root,
            &total_bytes,
        );

        std.mem.sort(ReadEntry, entries.items, {}, struct {
            fn lessThan(_: void, left: ReadEntry, right: ReadEntry) bool {
                return std.mem.lessThan(u8, left.relative_path, right.relative_path);
            }
        }.lessThan);

        const project_root = try allocator.dupe(u8, prepared.project_root);
        errdefer allocator.free(project_root);
        return .{
            .project_root = project_root,
            .entries = try entries.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        for (self.entries) |*entry| entry.deinit(allocator);
        allocator.free(self.entries);
        allocator.free(self.project_root);
        self.* = undefined;
    }

    pub fn materializeBaseline(self: *const Snapshot, allocator: std.mem.Allocator) !Materialized {
        return self.materialize(allocator, null);
    }

    pub fn materializeCandidate(
        self: *const Snapshot,
        allocator: std.mem.Allocator,
        prepared: *const change_set.PreparedChangeSet,
    ) !Materialized {
        return self.materialize(allocator, prepared);
    }

    fn materialize(
        self: *const Snapshot,
        allocator: std.mem.Allocator,
        overlay: ?*const change_set.PreparedChangeSet,
    ) !Materialized {
        var now: std.posix.timespec = undefined;
        _ = std.c.clock_gettime(@fromBackingInt(@intCast(@backingInt(std.posix.CLOCK.REALTIME))), &now);
        var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
        defer io_backend.deinit();
        const io = io_backend.io();
        var tmp_dir = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
        defer tmp_dir.close(io);
        const name = try createScratchDir(allocator, io, tmp_dir, @intCast(now.sec), @intCast(now.nsec));
        errdefer allocator.free(name);
        errdefer tmp_dir.deleteTree(io, name) catch {};
        const root = try std.fs.path.resolve(allocator, &.{ "/tmp", name });
        errdefer allocator.free(root);

        for (self.entries) |entry| {
            const bytes = entry.state.bytes() orelse continue;
            const target = try std.fs.path.resolve(allocator, &.{ root, entry.relative_path });
            defer allocator.free(target);
            switch (entry.kind) {
                .file => try writeOwnedFile(allocator, io, target, bytes),
                .sqlite_schema => {
                    const parent = std.fs.path.dirname(target) orelse return error.InvalidSnapshotPath;
                    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, parent);
                    try zts_cli.precompile_sql.execSqlite(allocator, target, bytes);
                },
            }
        }
        if (overlay) |prepared| {
            for (prepared.changes) |change| {
                const relative = common.relativeToRoot(prepared.project_root, change.resolved_path);
                const target = try std.fs.path.resolve(allocator, &.{ root, relative });
                defer allocator.free(target);
                try writeOwnedFile(allocator, io, target, change.candidate);
            }
        }
        return .{ .allocator = allocator, .scratch_name = name, .root = root };
    }

    pub fn recheck(self: *const Snapshot, allocator: std.mem.Allocator) !void {
        for (self.entries) |entry| {
            const resolved = common.resolveInsideWorkspace(allocator, self.project_root, entry.relative_path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.ProofReadSetChanged,
            };
            defer allocator.free(resolved);
            if (!std.mem.eql(u8, resolved, entry.absolute_path)) return error.ProofReadSetChanged;
            if (entry.kind == .sqlite_schema) {
                const schema = readSqliteSchema(allocator, entry.absolute_path) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    // A missing file, a replaced file, or a database that cannot be read.
                    else => return error.ProofReadSetChanged,
                };
                defer allocator.free(schema);
                const live = digestSchema(schema);
                if (!std.mem.eql(u8, &live, &entry.sha256)) return error.ProofReadSetChanged;
                continue;
            }
            const current = zts.file_io.readFile(allocator, entry.absolute_path, max_read_file_bytes) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            defer if (current) |bytes| allocator.free(bytes);
            const digest = digestReadState(current);
            if (!std.mem.eql(u8, &digest, &entry.sha256)) return error.ProofReadSetChanged;
        }
    }
};

fn collectInputs(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_root: []const u8,
    directory: []const u8,
    entries: *std.ArrayList(ReadEntry),
    total_bytes: *usize,
) !void {
    var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (isExcludedName(entry.name)) continue;
        // The tools refuse these paths, so recheck could not reopen them and
        // their bytes must not reach a proof scratch directory.
        if (common.isSecretBasename(entry.name)) continue;
        const absolute = try std.fs.path.resolve(allocator, &.{ directory, entry.name });
        defer allocator.free(absolute);
        switch (entry.kind) {
            .directory => try collectInputs(allocator, io, project_root, absolute, entries, total_bytes),
            .file => {
                if (!isProofInput(entry.name)) continue;
                const relative = common.relativeToRoot(project_root, absolute);
                try appendPresent(allocator, entries, absolute, relative, total_bytes);
            },
            .sym_link => {
                if (isProofInput(entry.name)) return error.SymlinkProofInputUnsupported;
            },
            // exhaustive: special entries (devices, pipes, sockets, whiteouts, doors,
            // event ports, unknown) are neither source files nor directories; omitted
            // entries stay absent from materialized trees, and targeted or configured
            // paths are checked separately via statFile.
            else => {},
        }
    }
}

fn isExcludedName(name: []const u8) bool {
    const excluded = [_][]const u8{ ".git", ".zttp", ".zig-cache", "zig-out", "node_modules", "dist", "coverage" };
    for (excluded) |value| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

/// A database is a proof input only when `zttp.json` names it, and
/// `captureConfiguredInputs` reads the schema of that path whatever its
/// extension. The walk leaves every other database out: the proof never opens
/// one. A running server writes its database while a proof waits for the
/// commit, so the read set holds the schema and never the rows.
fn isProofInput(name: []const u8) bool {
    const extensions = [_][]const u8{ ".ts", ".js", ".json", ".sql" };
    for (extensions) |extension| if (std.mem.endsWith(u8, name, extension)) return true;
    return false;
}

fn containsAbsolute(entries: []const ReadEntry, absolute: []const u8) bool {
    for (entries) |entry| if (std.mem.eql(u8, entry.absolute_path, absolute)) return true;
    return false;
}

fn findAbsolute(entries: []const ReadEntry, absolute: []const u8) ?*const ReadEntry {
    for (entries) |*entry| if (std.mem.eql(u8, entry.absolute_path, absolute)) return entry;
    return null;
}

fn appendAbsent(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    absolute: []const u8,
    relative: []const u8,
) !void {
    if (containsAbsolute(entries.items, absolute)) return;
    try appendEntry(allocator, entries, absolute, relative, .absent, .file);
}

/// Reads one regular file into the read set, within the size limits.
fn appendPresent(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    absolute: []const u8,
    relative: []const u8,
    total_bytes: *usize,
) !void {
    const bytes = try zts.file_io.readFile(allocator, absolute, max_read_file_bytes);
    errdefer allocator.free(bytes);
    total_bytes.* = std.math.add(usize, total_bytes.*, bytes.len) catch return error.ProofReadSetTooLarge;
    if (total_bytes.* > max_read_set_bytes) return error.ProofReadSetTooLarge;
    try appendEntry(allocator, entries, absolute, relative, .{ .present = bytes }, .file);
}

/// Reads the schema of one SQLite database into the read set. The schema text
/// counts toward the size limits and the rows do not.
fn appendSchema(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    absolute: []const u8,
    relative: []const u8,
    total_bytes: *usize,
) !void {
    const schema = try zts_cli.precompile_sql.readDatabaseSchema(allocator, absolute);
    errdefer allocator.free(schema);
    if (schema.len > max_read_file_bytes) return error.ProofReadSetTooLarge;
    total_bytes.* = std.math.add(usize, total_bytes.*, schema.len) catch return error.ProofReadSetTooLarge;
    if (total_bytes.* > max_read_set_bytes) return error.ProofReadSetTooLarge;
    try appendEntry(allocator, entries, absolute, relative, .{ .present = schema }, .sqlite_schema);
}

/// True when the file starts with the SQLite header. A missing file is an error.
fn hasSqliteHeader(allocator: std.mem.Allocator, path: []const u8) !bool {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const fd = try std.posix.openatZ(std.posix.AT.FDCWD, path_z, .{ .ACCMODE = .RDONLY }, 0);
    defer std.Io.Threaded.closeFd(fd);
    var header: [sqlite_header.len]u8 = undefined;
    const count = try std.posix.read(fd, &header);
    return std.mem.eql(u8, header[0..count], sqlite_header);
}

/// The schema text of the database at `path`. A file that is not a SQLite
/// database is `error.NotSqliteDatabase`.
fn readSqliteSchema(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (!try hasSqliteHeader(allocator, path)) return error.NotSqliteDatabase;
    return zts_cli.precompile_sql.readDatabaseSchema(allocator, path);
}

/// The one place that appends an entry. It owns `state` only after it succeeds.
fn appendEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    absolute: []const u8,
    relative: []const u8,
    state: ReadState,
    kind: ReadKind,
) !void {
    if (entries.items.len >= max_read_entries) return error.ProofReadSetTooLarge;
    const owned_absolute = try allocator.dupe(u8, absolute);
    errdefer allocator.free(owned_absolute);
    const owned_relative = try allocator.dupe(u8, relative);
    errdefer allocator.free(owned_relative);
    try entries.append(allocator, .{
        .absolute_path = owned_absolute,
        .relative_path = owned_relative,
        .state = state,
        .sha256 = switch (kind) {
            .file => digestReadState(state.bytes()),
            .sqlite_schema => digestSchema(state.bytes() orelse ""),
        },
        .kind = kind,
    });
}

fn captureDiscoveryAbsences(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    project_root: []const u8,
    target: []const u8,
) !void {
    var current = std.fs.path.dirname(target) orelse return;
    while (common.isPathInsideRoot(project_root, current)) {
        const candidate = try std.fs.path.resolve(allocator, &.{ current, "zttp.json" });
        defer allocator.free(candidate);
        const relative = common.relativeToRoot(project_root, candidate);
        try captureAbsentIfMissing(allocator, entries, candidate, relative);
        if (std.mem.eql(u8, current, project_root)) break;
        current = std.fs.path.dirname(current) orelse break;
    }
}

fn captureNamedAbsence(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    root: []const u8,
    name: []const u8,
) !void {
    const absolute = try std.fs.path.resolve(allocator, &.{ root, name });
    defer allocator.free(absolute);
    try captureAbsentIfMissing(allocator, entries, absolute, name);
}

fn captureConfiguredInputs(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: *std.ArrayList(ReadEntry),
    project_root: []const u8,
    total_bytes: *usize,
) !void {
    const manifest_path = try std.fs.path.resolve(allocator, &.{ project_root, "zttp.json" });
    defer allocator.free(manifest_path);
    const manifest_stat = std.Io.Dir.cwd().statFile(io, manifest_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (manifest_stat.kind != .file) return error.InvalidProjectManifest;

    var config = try project_config.loadAbsolute(allocator, io, manifest_path);
    defer config.deinit(allocator);
    const entry_path = try config.resolvedEntry(allocator);
    defer allocator.free(entry_path);
    try captureNamedPath(allocator, io, entries, project_root, entry_path, total_bytes);
    if (try config.resolvedSqlitePath(allocator)) |path| {
        defer allocator.free(path);
        // The proof prepares statements against the schema and never reads a
        // row. Reading the schema keeps a row write from failing the commit.
        // An `.sql` file is schema text already and stays a byte input.
        const database = !std.mem.endsWith(u8, path, ".sql");
        try captureInput(allocator, io, entries, project_root, path, total_bytes, database);
    }
    if (try config.resolvedPolicyPath(allocator)) |path| {
        defer allocator.free(path);
        try captureNamedPath(allocator, io, entries, project_root, path, total_bytes);
    }
}

fn captureNamedPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: *std.ArrayList(ReadEntry),
    project_root: []const u8,
    absolute: []const u8,
    total_bytes: *usize,
) !void {
    try captureInput(allocator, io, entries, project_root, absolute, total_bytes, false);
}

/// `database` marks a path that may be a SQLite database. A file with the
/// SQLite header enters the read set as its schema. Any other file, such as an
/// empty file or a text file, enters it as bytes.
fn captureInput(
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: *std.ArrayList(ReadEntry),
    project_root: []const u8,
    absolute: []const u8,
    total_bytes: *usize,
    database: bool,
) !void {
    if (!common.isPathInsideRoot(project_root, absolute)) return error.ProofContextOutsideProject;
    const relative = common.relativeToRoot(project_root, absolute);
    // `recheck` resolves every entry through this call. A path that it would
    // refuse on every commit is refused here, before its bytes are read.
    const canonical = try common.resolveInsideWorkspace(allocator, project_root, relative);
    defer allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, absolute)) return error.SymlinkProofInputUnsupported;
    if (containsAbsolute(entries.items, absolute)) return;
    const stat = std.Io.Dir.cwd().statFile(io, absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return appendAbsent(allocator, entries, absolute, relative),
        else => return err,
    };
    if (stat.kind == .sym_link) return error.SymlinkProofInputUnsupported;
    if (stat.kind != .file) return error.NonRegularProofInput;
    if (database and try hasSqliteHeader(allocator, absolute)) {
        return appendSchema(allocator, entries, absolute, relative, total_bytes);
    }
    try appendPresent(allocator, entries, absolute, relative, total_bytes);
}

fn captureAbsentIfMissing(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ReadEntry),
    absolute: []const u8,
    relative: []const u8,
) !void {
    if (containsAbsolute(entries.items, absolute)) return;
    var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    _ = std.Io.Dir.cwd().statFile(io_backend.io(), absolute, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return appendAbsent(allocator, entries, absolute, relative),
        else => return err,
    };
}

fn writeOwnedFile(allocator: std.mem.Allocator, io: std.Io, target: []const u8, bytes: []const u8) !void {
    const parent = std.fs.path.dirname(target) orelse return error.InvalidSnapshotPath;
    try std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, parent);
    try zts.file_io.writeFile(allocator, target, bytes);
}

/// Domain-separated from `digestReadState`, so a schema entry never equals a
/// byte entry that holds the same text.
fn digestSchema(text: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("sqlite-schema\x00");
    hasher.update(text);
    return hasher.finalResult();
}

pub fn digestReadState(bytes: ?[]const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    if (bytes) |value| {
        hasher.update("present\x00");
        hasher.update(value);
    } else {
        hasher.update("absent\x00");
    }
    return hasher.finalResult();
}

const testing = std.testing;

test "snapshot materializes one baseline and aggregate candidate overlay" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old-a" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/helper.ts", .data = "old-helper" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    const tail = [_]@import("turn.zig").Change{.{ .file = "src/new.ts", .content = "new-file" }};
    var prepared = try change_set.prepare(testing.allocator, root, .{
        .file = "src/a.ts",
        .content = "new-a",
        .additional = &tail,
    });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);
    var baseline = try snapshot.materializeBaseline(testing.allocator);
    defer baseline.deinit();
    var candidate = try snapshot.materializeCandidate(testing.allocator, &prepared);
    defer candidate.deinit();

    const baseline_a = try baseline.pathFor(testing.allocator, "src/a.ts");
    defer testing.allocator.free(baseline_a);
    const candidate_a = try candidate.pathFor(testing.allocator, "src/a.ts");
    defer testing.allocator.free(candidate_a);
    const candidate_new = try candidate.pathFor(testing.allocator, "src/new.ts");
    defer testing.allocator.free(candidate_new);
    const before = try zts.file_io.readFile(testing.allocator, baseline_a, 64);
    defer testing.allocator.free(before);
    const after = try zts.file_io.readFile(testing.allocator, candidate_a, 64);
    defer testing.allocator.free(after);
    const added = try zts.file_io.readFile(testing.allocator, candidate_new, 64);
    defer testing.allocator.free(added);
    try testing.expectEqualStrings("old-a", before);
    try testing.expectEqualStrings("new-a", after);
    try testing.expectEqualStrings("new-file", added);
}

test "snapshot recheck detects changed and newly created proof inputs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);
    try snapshot.recheck(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "concurrent" });
    try testing.expectError(error.ProofReadSetChanged, snapshot.recheck(testing.allocator));
}

test "snapshot leaves secret-named files out of the read set and recheck passes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".env.local.json", .data = "{\"token\":\"secret-bytes\"}" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);
    try snapshot.recheck(testing.allocator);

    var baseline = try snapshot.materializeBaseline(testing.allocator);
    defer baseline.deinit();
    const copied = try baseline.pathFor(testing.allocator, ".env.local.json");
    defer testing.allocator.free(copied);
    try testing.expectError(error.FileNotFound, zts.file_io.readFile(testing.allocator, copied, 64));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "concurrent" });
    try testing.expectError(error.ProofReadSetChanged, snapshot.recheck(testing.allocator));
}

test "snapshot capture refuses a target edited after its baseline was prepared" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old-a" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new-a" });
    defer prepared.deinit(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "concurrent" });
    try testing.expectError(error.ProofReadSetChanged, Snapshot.capture(testing.allocator, &prepared));
    var contents: [64]u8 = undefined;
    const current = try tmp.dir.readFile(testing.io, "src/a.ts", &contents);
    try testing.expectEqualStrings("concurrent", current);
}

test "an existing target under an excluded directory name is captured with its bytes and recheck passes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src/coverage");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/coverage/quote.ts", .data = "old" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/coverage/quote.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);
    try snapshot.recheck(testing.allocator);

    var baseline = try snapshot.materializeBaseline(testing.allocator);
    defer baseline.deinit();
    const copied = try baseline.pathFor(testing.allocator, "src/coverage/quote.ts");
    defer testing.allocator.free(copied);
    const before = try zts.file_io.readFile(testing.allocator, copied, 64);
    defer testing.allocator.free(before);
    try testing.expectEqualStrings("old", before);
}

test "snapshot captures configured SQL and policy inputs regardless of extension" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "schema.custom", .data = "exact-schema" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "policy.custom", .data = "{\"profiles\":[]}" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/a.ts\",\"sqlite\":\"schema.custom\",\"policy\":\"policy.custom\"}",
    });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    var saw_schema = false;
    var saw_policy = false;
    for (snapshot.entries) |entry| {
        if (std.mem.eql(u8, entry.relative_path, "schema.custom")) saw_schema = entry.state == .present;
        if (std.mem.eql(u8, entry.relative_path, "policy.custom")) saw_policy = entry.state == .present;
    }
    try testing.expect(saw_schema);
    try testing.expect(saw_policy);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "schema.custom", .data = "changed-schema" });
    try testing.expectError(error.ProofReadSetChanged, snapshot.recheck(testing.allocator));
}

test "capture refuses a configured proof input with a secret name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".env.policy.json", .data = "{\"profiles\":[]}" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/a.ts\",\"policy\":\".env.policy.json\"}",
    });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    try testing.expectError(error.SecretPath, Snapshot.capture(testing.allocator, &prepared));
}

test "capture refuses a configured proof input reached through a symlink to a secret directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, ".env.d");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".env.d/policy.json", .data = "{\"profiles\":[]}" });
    try tmp.dir.symLink(testing.io, ".env.d", "conf", .{ .is_directory = true });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/a.ts\",\"policy\":\"conf/policy.json\"}",
    });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    try testing.expectError(error.SecretPath, Snapshot.capture(testing.allocator, &prepared));
}

test "capture refuses a configured proof input reached through a symlinked directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/policy.json", .data = "{\"profiles\":[]}" });
    try tmp.dir.symLink(testing.io, "real", "conf", .{ .is_directory = true });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/a.ts\",\"policy\":\"conf/policy.json\"}",
    });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    try testing.expectError(error.SymlinkProofInputUnsupported, Snapshot.capture(testing.allocator, &prepared));
}

fn captureAndRelease(allocator: std.mem.Allocator, prepared: *const change_set.PreparedChangeSet) !void {
    var snapshot = try Snapshot.capture(allocator, prepared);
    snapshot.deinit(allocator);
}

test "capture frees every allocation when an allocation fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    const tail = [_]@import("turn.zig").Change{.{ .file = "src/new.ts", .content = "new-file" }};
    var prepared = try change_set.prepare(testing.allocator, root, .{
        .file = "src/a.ts",
        .content = "new",
        .additional = &tail,
    });
    defer prepared.deinit(testing.allocator);
    // A property test: the standard library fails each allocation in turn.
    try testing.checkAllAllocationFailures(testing.allocator, captureAndRelease, .{&prepared});
}

test "scratch directory creation never reuses an existing directory" {
    var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
    defer io_backend.deinit();
    const io = io_backend.io();
    var tmp_dir = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer tmp_dir.close(io);

    // Pre-create the exact name the next call would pick.
    const taken = try testing.allocator.print("zttp-proof-7-7-{d}", .{scratch_counter.load(.seq_cst)});
    defer testing.allocator.free(taken);
    tmp_dir.deleteTree(io, taken) catch {};
    try std.Io.Dir.createDirPath(tmp_dir, io, taken);
    defer tmp_dir.deleteTree(io, taken) catch {};

    const name = try createScratchDir(testing.allocator, io, tmp_dir, 7, 7);
    defer testing.allocator.free(name);
    defer tmp_dir.deleteTree(io, name) catch {};
    try testing.expect(!std.mem.eql(u8, taken, name));
}

test "a captured target always matches its prepared baseline while the target changes underneath" {
    const SwapWorker = struct {
        dir: std.Io.Dir,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            const contents = [_][]const u8{ "edit", "old" };
            var index: usize = 0;
            while (!self.stop.load(.acquire)) {
                self.dir.writeFile(testing.io, .{ .sub_path = "src/.a.swap", .data = contents[index] }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                self.dir.rename("src/.a.swap", self.dir, "src/a.ts", testing.io) catch {
                    self.failed.store(true, .release);
                    return;
                };
                index = 1 - index;
            }
        }
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);

    var worker: SwapWorker = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, SwapWorker.run, .{&worker});
    var violations: usize = 0;
    var failure: ?anyerror = null;
    for (0..200) |_| {
        var snapshot = Snapshot.capture(testing.allocator, &prepared) catch |err| switch (err) {
            error.ProofReadSetChanged => continue,
            else => {
                failure = err;
                break;
            },
        };
        defer snapshot.deinit(testing.allocator);
        for (snapshot.entries) |entry| {
            if (!std.mem.eql(u8, entry.relative_path, "src/a.ts")) continue;
            if (!std.mem.eql(u8, &entry.sha256, &prepared.changes[0].baseline_sha256)) violations += 1;
        }
    }
    worker.stop.store(true, .release);
    thread.join();
    if (failure) |err| return err;
    try testing.expect(!worker.failed.load(.acquire));
    try testing.expectEqual(@as(usize, 0), violations);
}

test "capture leaves a database that zttp.json does not name out of the read set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.db", .data = "rows-1" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.sqlite", .data = "rows-1" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.sqlite3", .data = "rows-1" });
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), snapshot.entries.len);
    try testing.expectEqualStrings("src/a.ts", snapshot.entries[0].relative_path);
    try testing.expectEqualStrings("src/zttp.json", snapshot.entries[1].relative_path);
    try testing.expectEqualStrings("zttp.json", snapshot.entries[2].relative_path);
    // A running server writes its database while a proof waits for the commit.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.db", .data = "rows-2" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.sqlite", .data = "rows-2" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data.sqlite3", .data = "rows-2" });
    try snapshot.recheck(testing.allocator);
}

test "capture accepts a project with a database larger than the read limit that zttp.json does not name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    {
        var file = try tmp.dir.createFile(testing.io, "data.db", .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, max_read_file_bytes + 1);
    }
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    const root = try testing.allocator.dupe(u8, root_z);
    defer testing.allocator.free(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), snapshot.entries.len);
}

fn tmpRoot(tmp: *testing.TmpDir) ![]u8 {
    const root_z = try std.Io.Dir.realPathFileAlloc(tmp.dir, testing.io, ".", testing.allocator);
    defer testing.allocator.free(root_z);
    return testing.allocator.dupe(u8, root_z);
}

fn createUsersDatabase(root: []const u8) !void {
    const path = try std.fs.path.join(testing.allocator, &.{ root, "data.db" });
    defer testing.allocator.free(path);
    try zts_cli.precompile_sql.execSqlite(testing.allocator, path, "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT)");
}

fn findEntry(snapshot: *const Snapshot, relative: []const u8) ?*const ReadEntry {
    for (snapshot.entries) |*entry| if (std.mem.eql(u8, entry.relative_path, relative)) return entry;
    return null;
}

test "a configured database is recorded as its schema and a row write keeps the read set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zttp.json", .data = "{\"entry\":\"src/a.ts\",\"sqlite\":\"data.db\"}" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    try createUsersDatabase(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    const entry = findEntry(&snapshot, "data.db") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT);\n", entry.state.bytes().?);

    const db_path = try std.fs.path.join(testing.allocator, &.{ root, "data.db" });
    defer testing.allocator.free(db_path);
    try zts_cli.precompile_sql.execSqlite(testing.allocator, db_path, "INSERT INTO users(name) VALUES ('a')");
    try snapshot.recheck(testing.allocator);
    try zts_cli.precompile_sql.execSqlite(testing.allocator, db_path, "ALTER TABLE users ADD COLUMN email TEXT");
    try testing.expectError(error.ProofReadSetChanged, snapshot.recheck(testing.allocator));
}

test "a configured database over the read limit is captured as its schema" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zttp.json", .data = "{\"entry\":\"src/a.ts\",\"sqlite\":\"data.db\"}" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    const db_path = try std.fs.path.join(testing.allocator, &.{ root, "data.db" });
    defer testing.allocator.free(db_path);
    try zts_cli.precompile_sql.execSqlite(
        testing.allocator,
        db_path,
        "CREATE TABLE blobs(b BLOB); INSERT INTO blobs VALUES (zeroblob(33554433))",
    );
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    const entry = findEntry(&snapshot, "data.db") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("CREATE TABLE blobs(b BLOB);\n", entry.state.bytes().?);
}

test "a materialized baseline holds a database with the recorded schema" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zttp.json", .data = "{\"entry\":\"src/a.ts\",\"sqlite\":\"data.db\"}" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    try createUsersDatabase(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);
    var baseline = try snapshot.materializeBaseline(testing.allocator);
    defer baseline.deinit();

    const copy = try baseline.pathFor(testing.allocator, "data.db");
    defer testing.allocator.free(copy);
    const schema = try zts_cli.precompile_sql.readDatabaseSchema(testing.allocator, copy);
    defer testing.allocator.free(schema);
    try testing.expectEqualStrings("CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT);\n", schema);
}

test "recheck refuses a configured database replaced by a text file with the same schema" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.ts", .data = "old" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zttp.json", .data = "{\"entry\":\"src/a.ts\",\"sqlite\":\"data.db\"}" });
    const root = try tmpRoot(&tmp);
    defer testing.allocator.free(root);
    try createUsersDatabase(root);
    var prepared = try change_set.prepare(testing.allocator, root, .{ .file = "src/a.ts", .content = "new" });
    defer prepared.deinit(testing.allocator);
    var snapshot = try Snapshot.capture(testing.allocator, &prepared);
    defer snapshot.deinit(testing.allocator);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "data.db",
        .data = "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT);\n",
    });
    try testing.expectError(error.ProofReadSetChanged, snapshot.recheck(testing.allocator));
}
