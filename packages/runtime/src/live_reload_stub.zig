const std = @import("std");
const Server = @import("server.zig").Server;

pub const Options = struct {
    prove: bool = false,
    force_swap: bool = false,
    project_start: ?[]const u8 = null,
    sql_schema_path: ?[]const u8 = null,
};

/// The stub holds nothing: the minimal runtime refuses `--watch` and a source handler.
pub const InitialCheck = struct {
    pub fn take(checked: anytype) InitialCheck {
        _ = checked;
        return .{};
    }
};

pub const LiveReloadState = struct {
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        server: *Server,
        handler_path: []const u8,
        watch_paths: []const []const u8,
        source_dirs: []const []const u8,
        options: Options,
        initial: InitialCheck,
    ) LiveReloadState {
        _ = initial;
        _ = server;
        _ = handler_path;
        _ = watch_paths;
        _ = source_dirs;
        _ = options;
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LiveReloadState) void {
        _ = self;
    }

    pub fn run(self: *LiveReloadState, io: std.Io) !void {
        _ = self;
        _ = io;
        return error.LiveReloadUnavailable;
    }
};
