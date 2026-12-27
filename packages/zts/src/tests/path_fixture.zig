//! A path generator over one typed handler source, for tests.

const std = @import("std");
const source_frontend_mod = @import("zts-engine").source_frontend;
const handler_function_mod = @import("../handler_function.zig");
const pipeline_mod = @import("../pipeline.zig");
const PathGenerator = @import("../path_generator.zig").PathGenerator;

pub const TypedPathGeneratorFixture = struct {
    frontend: source_frontend_mod.DirectCheckSource = undefined,
    session: pipeline_mod.ModuleAnalysisSession = .{},
    generator: PathGenerator = undefined,

    pub fn init(
        self: *TypedPathGeneratorFixture,
        allocator: std.mem.Allocator,
        source: []const u8,
    ) !void {
        const path = "/app/path-generator.ts";
        try self.frontend.initCompileInPlace(allocator, allocator, source, path);
        errdefer self.frontend.deinit();
        const accepted = self.frontend.acceptedCapabilities() orelse return error.TestUnexpectedResult;

        var parsed = pipeline_mod.ParsedModule.fromAdmittedParser(
            &self.frontend.parser,
            accepted.root,
            accepted.atoms,
            path,
        );
        parsed.scopes = accepted.scopes;
        try self.session.initFull(allocator, parsed, .{
            .source_types = .{ .direct = path },
            .strict = true,
        });
        errdefer self.session.deinit();
        try self.session.complete();

        const resolved = try self.session.resolvedForReport();
        resolved.dropRepeatsOfTypeErrors();
        try std.testing.expectEqual(@as(usize, 0), resolved.boolDiagnostics().len);
        try std.testing.expectEqual(@as(usize, 0), resolved.typeDiagnostics().len);
        try std.testing.expectEqual(@as(usize, 0), resolved.strictDiagnostics().len);

        const handler_fn = handler_function_mod.findHandlerFunction(
            resolved.parsed.ir_view,
            resolved.parsed.root,
        ) orelse return error.HandlerNotFound;
        self.generator = PathGenerator.init(
            allocator,
            resolved.parsed.ir_view,
            resolved.parsed.atoms,
            try self.session.pathEffectFacts(),
        );
        errdefer self.generator.deinit();
        self.generator.facts.borrowed = try self.session.facts();
        try self.generator.generate(handler_fn);
    }

    pub fn deinit(self: *TypedPathGeneratorFixture) void {
        self.generator.deinit();
        self.session.deinit();
        self.frontend.deinit();
    }
};
