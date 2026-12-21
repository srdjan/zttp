//! The project context that `zttp check`, `zttp serve`, and the serve reload
//! give to the analyzer, so that one rule decides each of them.

const std = @import("std");
const project_config = @import("project_config");
const precompile = @import("precompile.zig");
const writeAllFd = @import("zts").file_io.writeAllFd;

pub const CheckContext = struct {
    analysis: project_config.AnalysisContext,
    /// The bytes of the policy that `zttp.json` names, or null for none.
    policy_source: ?[]u8,
    /// A schema path from the command line. It wins over the project's.
    explicit_sql_schema: ?[]const u8,

    pub const LoadError = error{ OutOfMemory, PolicyContextFailed };

    /// Discover the project of `start_path` (the working directory when null)
    /// and read its policy. A manifest or policy that cannot load gives
    /// `error.PolicyContextFailed`.
    pub fn load(
        allocator: std.mem.Allocator,
        start_path: ?[]const u8,
        explicit_sql_schema: ?[]const u8,
    ) LoadError!CheckContext {
        return loadBounded(allocator, start_path, null, explicit_sql_schema);
    }

    /// `load`, with the walk toward the root stopped at `stop_at_dir`.
    pub fn loadBounded(
        allocator: std.mem.Allocator,
        start_path: ?[]const u8,
        stop_at_dir: ?[]const u8,
        explicit_sql_schema: ?[]const u8,
    ) LoadError!CheckContext {
        var analysis = project_config.discoverAnalysisContext(allocator, start_path, stop_at_dir) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.PolicyContextFailed,
        };
        errdefer analysis.deinit(allocator);
        const policy_source = analysis.readPolicySource(allocator) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.PolicyContextFailed,
        };
        return .{
            .analysis = analysis,
            .policy_source = policy_source,
            .explicit_sql_schema = explicit_sql_schema,
        };
    }

    pub fn deinit(self: *CheckContext, allocator: std.mem.Allocator) void {
        if (self.policy_source) |bytes| allocator.free(bytes);
        self.analysis.deinit(allocator);
        self.* = undefined;
    }

    /// The options of one check. They borrow from `self`.
    pub fn options(self: *const CheckContext, json_mode: bool) precompile.CheckOptions {
        return .{
            .sql_schema_path = self.explicit_sql_schema orelse self.analysis.sqlite,
            .json_mode = json_mode,
            .policy_source = self.policy_source,
            .required_properties = self.analysis.required_properties,
        };
    }
};

/// Write the proof card of a text-mode check to stderr. Nothing is written when
/// the card is empty.
pub fn printProofCard(allocator: std.mem.Allocator, result: *const precompile.CheckResult, target: []const u8) void {
    var card_buf: std.ArrayList(u8) = .empty;
    defer card_buf.deinit(allocator);
    var card_aw: std.Io.Writer.Allocating = .fromArrayList(allocator, &card_buf);
    precompile.formatProofCard(&card_aw.writer, result, target);
    card_buf = card_aw.toArrayList();
    if (card_buf.items.len > 0) {
        writeAllFd(std.c.STDERR_FILENO, card_buf.items) catch {};
    }
}

test "CheckContext.load reads the project policy again on each load, and an explicit schema wins" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"src/handler.ts\",\"policy\":\"policy.json\",\"sqlite\":\"schema.sql\",\"requiredProperties\":[\"deterministic\"]}",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "policy.json", .data = "{\"env\":{\"allow\":[\"FIRST\"]}}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/handler.ts", .data = "" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "src/handler.ts", allocator);
    defer allocator.free(handler_path);

    var first = try CheckContext.load(allocator, handler_path, "explicit.sql");
    defer first.deinit(allocator);
    const first_options = first.options(false);
    try std.testing.expectEqualStrings("{\"env\":{\"allow\":[\"FIRST\"]}}", first_options.policy_source.?);
    try std.testing.expectEqualStrings("explicit.sql", first_options.sql_schema_path.?);
    try std.testing.expectEqual(@as(usize, 1), first_options.required_properties.len);
    try std.testing.expectEqualStrings("deterministic", first_options.required_properties[0]);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "policy.json", .data = "{\"env\":{\"allow\":[\"SECOND\"]}}" });
    var second = try CheckContext.load(allocator, handler_path, null);
    defer second.deinit(allocator);
    try std.testing.expectEqualStrings("{\"env\":{\"allow\":[\"SECOND\"]}}", second.options(false).policy_source.?);
}

test "CheckContext.load takes the policy of the manifest nearest to the handler" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zttp.json",
        .data = "{\"entry\":\"sub/handler.ts\",\"policy\":\"policy.json\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "policy.json", .data = "{\"env\":{\"allow\":[\"APP_NAME\"]}}" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sub/zttp.json",
        .data = "{\"entry\":\"handler.ts\",\"policy\":\"sub-policy.json\"}",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/sub-policy.json", .data = "{\"env\":{\"allow\":[\"SUB_NAME\"]}}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/handler.ts", .data = "" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "sub/handler.ts", allocator);
    defer allocator.free(handler_path);

    var context = try CheckContext.load(allocator, handler_path, null);
    defer context.deinit(allocator);
    try std.testing.expectEqualStrings("{\"env\":{\"allow\":[\"SUB_NAME\"]}}", context.options(false).policy_source.?);
}
