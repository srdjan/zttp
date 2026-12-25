//! Compile-Time Fault Coverage Analysis
//!
//! Consumes the PathGenerator's enumerated execution paths and analyzes how
//! the handler responds to each I/O failure mode. Produces a FaultCoverageReport
//! containing per-call-site entries, an overall coverage grade, and diagnostics
//! for suspicious failure handling (e.g., 2xx on auth failure).
//!
//! This is possible because zttp's virtual modules have known failure modes
//! declared via FailureSeverity in their FunctionBinding, and the PathGenerator
//! already enumerates every success/failure fork with constraints.
//!
//! The checker does NOT prescribe correct status codes. It warns about structural
//! patterns that are overwhelmingly correlated with bugs (returning 200 when
//! JWT verification fails) and produces a coverage matrix as a build artifact.

const std = @import("std");
const mb = @import("zts-engine").module_binding;
const builtin_modules = @import("zts-engine").builtin_modules;
const atom_table = @import("zts-engine").atom_table;
const parser_mod = @import("zts-engine").parser;
const path_gen = @import("path_generator.zig");
const effect_inference = @import("effect_inference.zig");
const handler_function_mod = @import("handler_function.zig");
const intrinsic_lowering = @import("intrinsic_lowering.zig");
const type_env_mod = @import("type_env.zig");
const type_pool_mod = @import("type_pool.zig");

const Constraint = path_gen.Constraint;
const StubInfo = path_gen.StubInfo;
const GeneratedTest = path_gen.GeneratedTest;
const IrView = parser_mod.IrView;
const ResponseStatus = path_gen.ResponseStatus;

// ---------------------------------------------------------------------------
// Diagnostic types
// ---------------------------------------------------------------------------

pub const Severity = enum {
    warning,
    info,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .warning => "warning",
            .info => "info",
        };
    }
};

pub const DiagnosticKind = enum {
    success_on_critical_failure,
    success_on_upstream_failure,
    /// The failure path of a critical site returns a status the analysis could
    /// not read. The path is neither proven 2xx nor proven non-2xx, so the site
    /// stays flagged and `fault_covered` stays refused.
    unknown_status_on_critical_failure,
    /// The same for an upstream site. It is information only: the field
    /// `upstream_fallback` counts proven 2xx fallbacks and is not set.
    unknown_status_on_upstream_failure,
    /// A path can answer 2xx and never reads the result of a critical call that
    /// it made. The result can be a failure there, so `fault_covered` is refused.
    unread_critical_result,
};

pub const Diagnostic = struct {
    severity: Severity,
    kind: DiagnosticKind,
    func_name: []const u8,
    module_name: []const u8,
    path_name: []const u8,
    status: ResponseStatus,
    message: []const u8,
};

// ---------------------------------------------------------------------------
// Per-call-site entry in the coverage report
// ---------------------------------------------------------------------------

pub const CallSiteEntry = struct {
    func: []const u8,
    module: []const u8,
    severity: mb.FailureSeverity,
    has_failure_path: bool,
    failure_status: ResponseStatus,
    flagged: bool,
    /// A failure path of an upstream site returns 2xx. The site is covered, and
    /// this records that the 2xx may be a fallback the author meant.
    upstream_fallback: bool = false,
};

// ---------------------------------------------------------------------------
// Coverage report
// ---------------------------------------------------------------------------

pub const FaultCoverageReport = struct {
    entries: []const CallSiteEntry,
    diagnostics: []const Diagnostic,
    total_failable: u32,
    covered: u32,
    warning_count: u32,
    /// Covered upstream sites whose failure path returns 2xx. They stay covered
    /// (a fallback may be intended), and this count makes them visible.
    upstream_fallback_sites: u32 = 0,

    pub fn isCovered(self: FaultCoverageReport) bool {
        return self.covered == self.total_failable;
    }

    pub fn isClean(self: FaultCoverageReport) bool {
        return self.isCovered() and self.warning_count == 0;
    }
};

// ---------------------------------------------------------------------------
// FaultCoverageChecker
// ---------------------------------------------------------------------------

pub const FaultCoverageChecker = struct {
    allocator: std.mem.Allocator,
    tests: []const GeneratedTest,
    entries: std.ArrayList(CallSiteEntry),
    diagnostics: std.ArrayList(Diagnostic),

    pub fn init(allocator: std.mem.Allocator, tests: []const GeneratedTest) FaultCoverageChecker {
        return .{
            .allocator = allocator,
            .tests = tests,
            .entries = .empty,
            .diagnostics = .empty,
        };
    }

    pub fn deinit(self: *FaultCoverageChecker) void {
        self.entries.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
    }

    pub fn analyze(self: *FaultCoverageChecker) !void {
        var seen_funcs = std.StringHashMapUnmanaged(CallSiteEntry).empty;
        defer {
            var key_iter = seen_funcs.iterator();
            while (key_iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            seen_funcs.deinit(self.allocator);
        }

        for (self.tests) |test_case| {
            // Seed every failable site on every emitted path, on the handler
            // root as on route roots, including calls whose result the path
            // never branches on. A constraint below can prove that this exact
            // site has a failure path. Another call to the same module
            // function cannot lend it coverage, so every entry is keyed by its
            // call site.
            for (test_case.io_stubs.items) |stub| {
                const seeded = try self.getOrPutEntry(
                    &seen_funcs,
                    stub.module,
                    stub.func,
                    routedCallSiteId(test_case, stub.call_site, stub.seq),
                ) orelse continue;
                // `export() ?? fallback`: the fallback is the explicit failure
                // path for an absent value. The site is covered, and the
                // path's status is not a failure status, so nothing is flagged.
                if (stub.absent_handled) {
                    seeded.has_failure_path = true;
                    seeded.failure_status = test_case.expected_status;
                }
            }

            for (test_case.constraints) |c| {
                // `countedSite` is the one definition of which constraints name
                // a call this checker counts; the generator's unseen-call scan
                // uses it too, so the two cannot disagree. A request shape or a
                // status test names no call and is skipped.
                const info: StubInfo = c.countedSite() orelse continue;

                const entry = try self.getOrPutEntry(
                    &seen_funcs,
                    info.module,
                    info.func,
                    routedCallSiteId(test_case, info.call_site, 0),
                ) orelse continue;

                if (c.isFailure()) {
                    entry.has_failure_path = true;
                    entry.failure_status = test_case.expected_status;
                    try self.checkFailurePath(entry, test_case);
                }
            }
        }

        for (self.tests) |test_case| try self.checkUnreadResults(&seen_funcs, test_case);

        // Collect entries sorted by function name for deterministic output
        var func_names: std.ArrayList([]const u8) = .empty;
        defer func_names.deinit(self.allocator);
        var it = seen_funcs.iterator();
        while (it.next()) |kv| {
            try func_names.append(self.allocator, kv.key_ptr.*);
        }
        std.mem.sort([]const u8, func_names.items, {}, struct {
            fn cmp(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.cmp);

        for (func_names.items) |name| {
            try self.entries.append(self.allocator, seen_funcs.get(name).?);
        }
    }

    fn getOrPutEntry(
        self: *FaultCoverageChecker,
        seen: *std.StringHashMapUnmanaged(CallSiteEntry),
        module: []const u8,
        func: []const u8,
        call_site: u64,
    ) !?*CallSiteEntry {
        const key = try self.allocator.print("{d}\x00{s}\x00{s}", .{ call_site, module, func });
        const gop = seen.getOrPut(self.allocator, key) catch |err| {
            self.allocator.free(key);
            return err;
        };
        if (!gop.found_existing) {
            const severity = lookupSeverity(module, func);
            if (severity == .none) {
                _ = seen.remove(key);
                self.allocator.free(key);
                return null;
            }
            gop.value_ptr.* = .{
                .func = func,
                .module = module,
                .severity = severity,
                .has_failure_path = false,
                .failure_status = .unknown,
                .flagged = false,
            };
        } else {
            self.allocator.free(key);
        }
        return gop.value_ptr;
    }

    fn routedCallSiteId(
        test_case: GeneratedTest,
        call_site: path_gen.NodeIndex,
        fallback_seq: u32,
    ) u64 {
        const local_site: u32 = if (call_site == path_gen.null_node)
            std.math.maxInt(u32) - fallback_seq
        else
            call_site;
        return (@as(u64, test_case.root_function) << 32) | local_site;
    }

    /// Whether a constraint of this path names the call at `call_site`. A call
    /// with no site cannot be found, so it counts as unread.
    fn readsResult(test_case: GeneratedTest, call_site: path_gen.NodeIndex) bool {
        if (call_site == path_gen.null_node) return false;
        for (test_case.constraints) |c| {
            const info = c.countedSite() orelse continue;
            if (info.call_site == call_site) return true;
        }
        return false;
    }

    /// Flag each critical call that this path made and never read before a 2xx
    /// or an unknown status. The two exits below cannot admit a false proof: a
    /// site with no failure path is not covered, and a loop makes the path set a
    /// summary. The code can read the result there where the walk cannot see it.
    fn checkUnreadResults(
        self: *FaultCoverageChecker,
        seen: *std.StringHashMapUnmanaged(CallSiteEntry),
        test_case: GeneratedTest,
    ) !void {
        if (test_case.after_loop) return;
        switch (test_case.expected_status) {
            .known => |code| if (code < 200 or code >= 300) return,
            .unknown => {},
        }
        for (test_case.io_stubs.items) |stub| {
            const entry = try self.getOrPutEntry(
                seen,
                stub.module,
                stub.func,
                routedCallSiteId(test_case, stub.call_site, stub.seq),
            ) orelse continue;
            if (entry.severity != .critical or !entry.has_failure_path) continue;
            if (readsResult(test_case, stub.call_site)) continue;
            entry.flagged = true;
            try self.diagnostics.append(self.allocator, .{
                .severity = .warning,
                .kind = .unread_critical_result,
                .func_name = entry.func,
                .module_name = entry.module,
                .path_name = test_case.name,
                .status = test_case.expected_status,
                .message = "handler can return 2xx without reading an auth/validation result",
            });
        }
    }

    fn checkFailurePath(
        self: *FaultCoverageChecker,
        entry: *CallSiteEntry,
        test_case: GeneratedTest,
    ) !void {
        const status = test_case.expected_status;
        switch (status) {
            .known => |code| if (code < 200 or code >= 300) return,
            .unknown => return self.recordUnknownStatus(entry, test_case),
        }

        switch (entry.severity) {
            .critical => {
                entry.flagged = true;
                const message = "handler returns 2xx when auth/validation fails";
                try self.diagnostics.append(self.allocator, .{
                    .severity = .warning,
                    .kind = .success_on_critical_failure,
                    .func_name = entry.func,
                    .module_name = entry.module,
                    .path_name = test_case.name,
                    .status = status,
                    .message = message,
                });
            },
            .upstream => {
                entry.upstream_fallback = true;
                const message = "handler returns 2xx on upstream failure (graceful degradation?)";
                try self.diagnostics.append(self.allocator, .{
                    .severity = .info,
                    .kind = .success_on_upstream_failure,
                    .func_name = entry.func,
                    .module_name = entry.module,
                    .path_name = test_case.name,
                    .status = status,
                    .message = message,
                });
            },
            .expected, .none => {},
        }
    }

    /// A failure path whose status the analysis cannot read. A critical site is
    /// flagged, as for a 2xx, because the handler may answer success when auth
    /// or validation fails and the analysis cannot say it does not. An upstream
    /// site gets an info diagnostic only.
    fn recordUnknownStatus(
        self: *FaultCoverageChecker,
        entry: *CallSiteEntry,
        test_case: GeneratedTest,
    ) !void {
        switch (entry.severity) {
            .critical => {
                entry.flagged = true;
                try self.diagnostics.append(self.allocator, .{
                    .severity = .warning,
                    .kind = .unknown_status_on_critical_failure,
                    .func_name = entry.func,
                    .module_name = entry.module,
                    .path_name = test_case.name,
                    .status = .unknown,
                    .message = "the failure path returns a status the analysis cannot read",
                });
            },
            .upstream => {
                try self.diagnostics.append(self.allocator, .{
                    .severity = .info,
                    .kind = .unknown_status_on_upstream_failure,
                    .func_name = entry.func,
                    .module_name = entry.module,
                    .path_name = test_case.name,
                    .status = .unknown,
                    .message = "the failure path returns a status the analysis cannot read",
                });
            },
            .expected, .none => {},
        }
    }

    pub fn getReport(self: *const FaultCoverageChecker) FaultCoverageReport {
        var total_failable: u32 = 0;
        var covered: u32 = 0;
        var warning_count: u32 = 0;
        var upstream_fallback_sites: u32 = 0;

        for (self.entries.items) |entry| {
            total_failable += 1;
            if (entry.has_failure_path) covered += 1;
            if (entry.has_failure_path and entry.upstream_fallback) upstream_fallback_sites += 1;
        }
        for (self.diagnostics.items) |diag| {
            if (diag.severity == .warning) warning_count += 1;
        }

        return .{
            .entries = self.entries.items,
            .diagnostics = self.diagnostics.items,
            .total_failable = total_failable,
            .covered = covered,
            .warning_count = warning_count,
            .upstream_fallback_sites = upstream_fallback_sites,
        };
    }

    pub fn formatMatrix(self: *const FaultCoverageChecker, report: FaultCoverageReport, writer: anytype) !void {
        if (report.total_failable == 0) return;

        try writer.writeAll("\nFAULT COVERAGE:\n");

        for (self.entries.items) |entry| {
            try writer.print("  {s:<20}{s:<10}", .{ entry.func, entry.module });

            if (entry.has_failure_path) {
                switch (entry.failure_status) {
                    .known => |code| try writer.print("failure -> {d}", .{code}),
                    .unknown => try writer.writeAll("failure -> ?"),
                }
                if (!entry.flagged) {
                    if (entry.severity == .expected) {
                        try writer.writeAll("  OK (graceful)");
                    } else {
                        try writer.writeAll("  OK");
                    }
                } else {
                    try writer.writeAll("  WARNING");
                }
            } else {
                try writer.writeAll("no failure path");
            }

            try writer.writeByte('\n');
        }

        try writer.print("\n  Coverage: {d}/{d} failure modes handled\n", .{
            report.covered, report.total_failable,
        });
        try writer.print("  Warnings: {d}\n", .{report.warning_count});
    }

    pub fn formatDiagnostics(self: *const FaultCoverageChecker, writer: anytype) !void {
        for (self.diagnostics.items) |diag| {
            if (diag.severity != .warning) continue;
            try writer.print("fault-coverage {s}: {s}\n", .{ diag.severity.label(), diag.message });
            try writer.print("  function: {s} (zttp:{s})\n", .{ diag.func_name, diag.module_name });
            try writer.print("  path: {s}\n", .{diag.path_name});
            switch (diag.status) {
                .known => |code| try writer.print("  status: {d}\n\n", .{code}),
                .unknown => try writer.writeAll("  status: unknown\n\n"),
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn lookupSeverity(module_name: []const u8, func_name: []const u8) mb.FailureSeverity {
    for (&builtin_modules.all) |*binding| {
        if (!std.mem.eql(u8, binding.name, module_name) and !std.mem.eql(u8, binding.specifier, module_name)) continue;
        for (binding.exports) |*candidate| {
            if (std.mem.eql(u8, candidate.name, func_name)) {
                return candidate.failure_severity;
            }
        }
    }
    return .none;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const SourceFaultCoverage = struct {
    clean: bool,
    total_failable: u32,
    covered: u32,
    unseen_calls: usize,
    paths_exhaustive: bool,
    upstream_fallback_sites: u32,
    warning_count: u32,
};

const TypedFaultCoverageFixture = struct {
    paths: path_gen.TypedPathGeneratorFixture = .{},
    checker: FaultCoverageChecker = undefined,

    fn init(self: *TypedFaultCoverageFixture, allocator: std.mem.Allocator, source: []const u8) !void {
        try self.paths.init(allocator, source);
        errdefer self.paths.deinit();
        self.checker = FaultCoverageChecker.init(allocator, self.paths.generator.getTests());
        errdefer self.checker.deinit();
        try self.checker.analyze();
    }

    fn deinit(self: *TypedFaultCoverageFixture) void {
        self.checker.deinit();
        self.paths.deinit();
    }

    fn report(self: *const TypedFaultCoverageFixture) FaultCoverageReport {
        return self.checker.getReport();
    }
};

test "typed critical 2xx and upstream fallback keep distinct fault reports" {
    const critical_source =
        \\import { decodeQuery } from "zttp:decode";
        \\export function handler(req: Request): Response {
        \\  const decoded = decodeQuery("fixture.query", {});
        \\  if (!decoded.ok) { return Response.text("fixture unavailable", { status: 202 }); }
        \\  return Response.text("valid");
        \\}
    ;
    const upstream_source =
        \\import { fetch } from "zttp:fetch";
        \\export function handler(req: Request): Response {
        \\  const response = fetch("https://example.invalid/fixture");
        \\  if (!response.ok) { return Response.text("fixture unavailable", { status: 202 }); }
        \\  return Response.text("live");
        \\}
    ;

    var critical: TypedFaultCoverageFixture = .{};
    try critical.init(std.testing.allocator, critical_source);
    defer critical.deinit();
    const critical_report = critical.report();
    try std.testing.expectEqualDeep(FaultCoverageReport{
        .entries = &.{.{
            .func = "decodeQuery",
            .module = "decode",
            .severity = .critical,
            .has_failure_path = true,
            .failure_status = .{ .known = 202 },
            .flagged = true,
        }},
        .diagnostics = &.{.{
            .severity = .warning,
            .kind = .success_on_critical_failure,
            .func_name = "decodeQuery",
            .module_name = "decode",
            .path_name = "path 1 !result.ok",
            .status = .{ .known = 202 },
            .message = "handler returns 2xx when auth/validation fails",
        }},
        .total_failable = 1,
        .covered = 1,
        .warning_count = 1,
        .upstream_fallback_sites = 0,
    }, critical_report);
    try std.testing.expect(!critical_report.isClean());
    try std.testing.expect(critical.paths.generator.faultAnalysisComplete());

    var upstream: TypedFaultCoverageFixture = .{};
    try upstream.init(std.testing.allocator, upstream_source);
    defer upstream.deinit();
    const upstream_report = upstream.report();
    try std.testing.expectEqualDeep(FaultCoverageReport{
        .entries = &.{.{
            .func = "fetch",
            .module = "fetch",
            .severity = .upstream,
            .has_failure_path = true,
            .failure_status = .{ .known = 202 },
            .flagged = false,
            .upstream_fallback = true,
        }},
        .diagnostics = &.{.{
            .severity = .info,
            .kind = .success_on_upstream_failure,
            .func_name = "fetch",
            .module_name = "fetch",
            .path_name = "path 1 !result.ok",
            .status = .{ .known = 202 },
            .message = "handler returns 2xx on upstream failure (graceful degradation?)",
        }},
        .total_failable = 1,
        .covered = 1,
        .warning_count = 0,
        .upstream_fallback_sites = 1,
    }, upstream_report);
    try std.testing.expect(upstream_report.isClean());
    try std.testing.expect(upstream.paths.generator.faultAnalysisComplete());
}

test "typed Result guard records a covered critical failure" {
    const source =
        \\import { decodeQuery } from "zttp:decode";
        \\export function handler(req: Request): Response {
        \\  const decoded = decodeQuery("fixture.query", {});
        \\  if (!decoded.ok) { return Response.text("invalid", { status: 422 }); }
        \\  return Response.text("valid");
        \\}
    ;

    var fixture: TypedFaultCoverageFixture = .{};
    try fixture.init(std.testing.allocator, source);
    defer fixture.deinit();
    const report = fixture.report();
    try std.testing.expectEqualDeep(FaultCoverageReport{
        .entries = &.{.{
            .func = "decodeQuery",
            .module = "decode",
            .severity = .critical,
            .has_failure_path = true,
            .failure_status = .{ .known = 422 },
            .flagged = false,
        }},
        .diagnostics = &.{},
        .total_failable = 1,
        .covered = 1,
        .warning_count = 0,
        .upstream_fallback_sites = 0,
    }, report);
    try std.testing.expect(report.isClean());
    try std.testing.expect(fixture.paths.generator.faultAnalysisComplete());
}

test "typed module initializer reports the exact unseen benign call" {
    const source =
        \\import { parseIso } from "zttp:time";
        \\const parsed = parseIso("2000-01-01T00:00:00.000Z");
        \\export function handler(req: Request): Response { return Response.text(String(parsed)); }
    ;

    var fixture: TypedFaultCoverageFixture = .{};
    try fixture.init(std.testing.allocator, source);
    defer fixture.deinit();
    const report = fixture.report();
    const unseen = fixture.paths.generator.unseenFailableCalls();
    try std.testing.expectEqual(@as(usize, 1), unseen.len);
    try std.testing.expectEqualStrings("time", unseen[0].module);
    try std.testing.expectEqualStrings("parseIso", unseen[0].func);
    try std.testing.expect(unseen[0].imported == null);
    const location = fixture.paths.generator.ir_view.getLoc(unseen[0].node) orelse
        return error.MissingUnseenCallLocation;
    try std.testing.expectEqual(@as(u32, 2), location.line);
    try std.testing.expectEqual(@as(u32, 24), location.column);
    try std.testing.expect(!fixture.paths.generator.faultAnalysisComplete());
    try std.testing.expect(fixture.paths.generator.pathsExhaustive());
    try std.testing.expectEqual(@as(usize, 1), fixture.paths.generator.getTests().len);
    try std.testing.expectEqual(@as(usize, 0), report.entries.len);
    try std.testing.expectEqual(@as(u32, 0), report.total_failable);
    try std.testing.expectEqual(@as(u32, 0), report.covered);
    try std.testing.expectEqual(@as(u32, 0), report.warning_count);
    try std.testing.expectEqual(@as(u32, 0), report.upstream_fallback_sites);
    try std.testing.expectEqual(@as(usize, 0), report.diagnostics.len);
}

fn analyzeSourceFaultCoverage(allocator: std.mem.Allocator, source: []const u8) !SourceFaultCoverage {
    var parser = try parser_mod.JsParser.initAdmission(allocator, allocator, source, .compile);
    defer parser.deinit();
    var atoms = atom_table.AtomTable.init(allocator);
    defer atoms.deinit();
    parser.setAtomTable(&atoms);

    const root = try parser.parse();
    var pool = type_pool_mod.TypePool.init(allocator);
    defer pool.deinit(allocator);
    var env = type_env_mod.TypeEnv.init(allocator, &pool);
    defer env.deinit();
    try env.populateSourceTypes(.{ .direct = .{
        .module_path = "/app/fault-coverage-test.ts",
        .store = &parser.type_store,
        .ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants),
        .atoms = &atoms,
    } });
    try intrinsic_lowering.validateSource(allocator, &parser, &atoms, &env);
    const ir_view = IrView.fromIRStore(&parser.nodes, &parser.constants);
    const handler_fn = handler_function_mod.findHandlerFunction(ir_view, root) orelse
        return error.HandlerNotFound;

    var effect_facts = try effect_inference.buildEffectFacts(allocator, ir_view, &atoms, root, .{});
    defer effect_facts.deinit(allocator);
    var generator = path_gen.PathGenerator.init(
        allocator,
        ir_view,
        &atoms,
        .{ .complete = &effect_facts },
    );
    defer generator.deinit();
    try generator.generate(handler_fn);

    var checker = FaultCoverageChecker.init(allocator, generator.getTests());
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    return .{
        .clean = report.isClean() and generator.faultAnalysisComplete(),
        .total_failable = report.total_failable,
        .covered = report.covered,
        .unseen_calls = generator.unseenFailableCalls().len,
        .paths_exhaustive = generator.pathsExhaustive(),
        .upstream_fallback_sites = report.upstream_fallback_sites,
        .warning_count = report.warning_count,
    };
}

test "fault coverage checks routerMatch route functions" {
    const direct_violation =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const auth = jwtVerify("token", "secret");
        \\  if (!auth.ok) { return Response.text("accepted"); }
        \\  return Response.text("ok");
        \\}
    ;
    const routed_violation =
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const auth = jwtVerify("token", "secret");
        \\  if (!auth.ok) { return Response.text("accepted"); }
        \\  return Response.text("ok");
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;
    const clean_routed =
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const auth = jwtVerify("token", "secret");
        \\  if (!auth.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    const direct = try analyzeSourceFaultCoverage(std.testing.allocator, direct_violation);
    const routed = try analyzeSourceFaultCoverage(std.testing.allocator, routed_violation);
    const clean = try analyzeSourceFaultCoverage(std.testing.allocator, clean_routed);

    try std.testing.expect(!direct.clean);
    try std.testing.expect(!routed.clean);
    try std.testing.expect(clean.clean);
    try std.testing.expectEqual(direct.total_failable + 1, routed.total_failable);
    try std.testing.expectEqual(routed.total_failable, clean.total_failable);
}

test "fault coverage fails closed for unresolved routerMatch dispatch" {
    const source =
        \\import { routerMatch } from "zttp:router";
        \\function handler(req) {
        \\  const found = routerMatch(req.routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(!coverage.clean);
    try std.testing.expect(!coverage.paths_exhaustive);
}

test "a routed call site cannot borrow fault coverage from the handler" {
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  jwtVerify("route-token", "secret");
        \\  return Response.text("ok");
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const auth = jwtVerify("handler-token", "secret");
        \\  if (!auth.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  return found.handler(req);
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(!coverage.clean);
    try std.testing.expectEqual(@as(u32, 3), coverage.total_failable);
}

test "fault coverage fails closed when the handler discards a route response" {
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\import { routerMatch } from "zttp:router";
        \\function route(req) {
        \\  const auth = jwtVerify("token", "secret");
        \\  if (!auth.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
        \\const routes = { "GET /probe": route };
        \\function handler(req) {
        \\  const found = routerMatch(routes, req);
        \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
        \\  found.handler(req);
        \\  return Response.text("discarded route response");
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(!coverage.clean);
    try std.testing.expect(!coverage.paths_exhaustive);
}

test "an unbranched handler call is an uncovered site" {
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  jwtVerify("token", "secret");
        \\  return Response.text("ok");
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 0), coverage.covered);
    try std.testing.expect(!coverage.clean);
}

/// One probe of the handler root: a handler body and the verdict it must get.
/// Every probe holds one checked `jwtVerify` beside a second failable call in
/// one position, so a hidden position is the only difference between a probe
/// and the `one checked call` control.
const FaultProbe = struct {
    name: []const u8,
    source: []const u8,
    clean: bool,
};

const probe_prefix =
    \\import { match } from "zttp:core";
    \\import { jwtVerify } from "zttp:auth";
    \\import { env } from "zttp:env";
    \\import { logInfo } from "zttp:log";
    \\function wrap(r) {
    \\  return r;
    \\}
    \\
;

const fault_probes = [_]FaultProbe{
    // Controls: these hold before and after the second call is added.
    .{ .name = "one checked call", .clean = true, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "two calls, both checked", .clean = true, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!b.ok) { return Response.text("forbidden", { status: 403 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "optional read answered by ??", .clean = true, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const name = env("NAME") ?? "anon";
        \\  return Response.text(name);
        \\}
    },
    // Wrong trues today: the second call is real and nothing counts it.
    .{ .name = "second call unchecked (p8)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "second call inline (f2)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text(jwtVerify("t2", "secret").error);
        \\}
    },
    .{ .name = "second call in a helper (f3)", .clean = false, .source = probe_prefix ++
        \\function load() {
        \\  const r = jwtVerify("t2", "secret");
        \\  return r;
        \\}
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const b = load();
        \\  return Response.json({ b: b });
        \\}
    },
    .{ .name = "second call bound then matched (f6)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const b = jwtVerify("t2", "secret");
        \\  return match(b.ok)
        \\    .with(true, () => Response.text("ok"))
        \\    .with(false, () => Response.text("forbidden", { status: 403 }))
        \\    .exhaustive();
        \\}
    },
    .{ .name = "second call as an argument (f12)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const b = wrap(jwtVerify("t2", "secret"));
        \\  return Response.json({ b: b });
        \\}
    },
    .{ .name = "second call in a branch that does not return (f14)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  if (req.method === "POST") {
        \\    const b = jwtVerify("t2", "secret");
        \\    logInfo(b.error, {});
        \\  }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "failable export held in a const and called later", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const verify = jwtVerify;
        \\  const b = verify("t2", "secret");
        \\  return Response.json({ b: b });
        \\}
    },
    .{ .name = "failable export passed as a callback", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const rows = ["t2"].map(jwtVerify);
        \\  return Response.json({ rows: rows });
        \\}
    },
    .{ .name = "checked call in a summarized loop (f7)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  for (const i of range(2)) {
        \\    const a = jwtVerify("t1", "secret");
        \\    if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  }
        \\  return Response.text("ok");
        \\}
    },
    // Already false today. U1 must not make these true.
    .{ .name = "alias of a checked result (f4)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const r = jwtVerify("t1", "secret");
        \\  const r2 = r;
        \\  if (!r2.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "result never checked (p3)", .clean = false, .source = probe_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  return Response.text("ok");
        \\}
    },
};

test "a failable call in a position the walk cannot see blocks fault coverage" {
    // The census must run every probe: a loop that skipped them would pass.
    try std.testing.expectEqual(@as(usize, 14), fault_probes.len);
    var held: usize = 0;
    var blocked: usize = 0;
    var mismatched: usize = 0;
    for (fault_probes) |probe| {
        const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, probe.source);
        if (probe.clean != coverage.clean) {
            std.debug.print("fault probe '{s}': expected clean={}, got clean={}\n", .{ probe.name, probe.clean, coverage.clean });
            mismatched += 1;
        }
        if (probe.clean) held += 1 else blocked += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), mismatched);
    try std.testing.expectEqual(@as(usize, 3), held);
    try std.testing.expectEqual(@as(usize, 11), blocked);
}

test "empty test list produces a report that holds vacuously" {
    const tests: []const GeneratedTest = &.{};
    var checker = FaultCoverageChecker.init(std.testing.allocator, tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 0), report.total_failable);
    try std.testing.expect(report.isCovered());
    try std.testing.expect(report.isClean());
}

test "critical failure with 2xx produces warning" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "path 1 !result.ok",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 200 },
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 1), report.total_failable);
    try std.testing.expectEqual(@as(u32, 1), report.covered);
    try std.testing.expectEqual(@as(u32, 1), report.warning_count);
    try std.testing.expect(report.isCovered());
    try std.testing.expect(!report.isClean());
}

test "critical failure with an unknown status is flagged and prints failure -> ?" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "path 1 !result.ok",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .unknown,
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 1), report.covered);
    try std.testing.expectEqual(@as(u32, 1), report.warning_count);
    try std.testing.expect(!report.isClean());
    try std.testing.expectEqual(DiagnosticKind.unknown_status_on_critical_failure, checker.diagnostics.items[0].kind);
    try std.testing.expectEqualStrings("the failure path returns a status the analysis cannot read", checker.diagnostics.items[0].message);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try checker.formatMatrix(report, &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "failure -> ?  WARNING") != null);
}

test "upstream failure with an unknown status is information and sets no fallback" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "fetch", .func = "fetch", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "path 1 !result.ok",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .unknown,
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 0), report.warning_count);
    try std.testing.expectEqual(@as(u32, 0), report.upstream_fallback_sites);
    try std.testing.expectEqual(@as(usize, 1), checker.diagnostics.items.len);
    try std.testing.expectEqual(DiagnosticKind.unknown_status_on_upstream_failure, checker.diagnostics.items[0].kind);
    try std.testing.expectEqual(Severity.info, checker.diagnostics.items[0].severity);
}

test "critical failure with 403 produces no warning" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "path 1 !result.ok",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 403 },
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 1), report.total_failable);
    try std.testing.expectEqual(@as(u32, 1), report.covered);
    try std.testing.expectEqual(@as(u32, 0), report.warning_count);
    try std.testing.expect(report.isClean());
}

test "expected failure (cache miss) with 200 produces no warning" {
    const constraints = [_]Constraint{
        .{ .stub_falsy = .{ .module = "cache", .func = "cacheGet", .returns = .optional_string } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "path 1 cache miss",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 200 },
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 1), report.total_failable);
    try std.testing.expectEqual(@as(u32, 0), report.warning_count);
    try std.testing.expect(report.isClean());
}

test "multiple call sites tracked independently" {
    const constraints_ok = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const constraints_bad = [_]Constraint{
        .{ .result_not_ok = .{ .module = "validate", .func = "validateJson", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "jwt failure",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 403 },
            .io_stubs = .empty,
            .constraints = &constraints_ok,
        },
        .{
            .name = "validation failure",
            .method = "POST",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 200 },
            .io_stubs = .empty,
            .constraints = &constraints_bad,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 2), report.total_failable);
    try std.testing.expectEqual(@as(u32, 2), report.covered);
    try std.testing.expectEqual(@as(u32, 1), report.warning_count);
}

test "format matrix output" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const tests = [_]GeneratedTest{
        .{
            .name = "jwt failure",
            .method = "GET",
            .url = "/",
            .has_auth_header = false,
            .expected_status = .{ .known = 403 },
            .io_stubs = .empty,
            .constraints = &constraints,
        },
    };
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var aw: std.Io.Writer.Allocating = .fromArrayList(std.testing.allocator, &buf);
    try checker.formatMatrix(report, &aw.writer);
    buf = aw.toArrayList();
    const output = buf.items;
    try std.testing.expect(std.mem.find(u8, output, "FAULT COVERAGE") != null);
    try std.testing.expect(std.mem.find(u8, output, "jwtVerify") != null);
    try std.testing.expect(std.mem.find(u8, output, "1/1") != null);
}
test "a handler whose only failable call is unseen is not covered" {
    // One failable call, on no emitted path. The report counts zero sites, so
    // the report alone would say nothing. The verdict must still be false.
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function read() { return jwtVerify("t", "secret").error; }
        \\function handler(req) {
        \\  const again = read;
        \\  return Response.text(again());
        \\}
    ;

    // The alias is not expanded, so the call inside the closure stays unseen.
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 0), coverage.total_failable);
    try std.testing.expectEqual(@as(usize, 1), coverage.unseen_calls);
    try std.testing.expect(!coverage.clean);
}

test "a handler root counts each call to one function as its own site" {
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  if (!a.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!b.ok) { return Response.text("forbidden", { status: 403 }); }
        \\  return Response.text("ok");
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 2), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 2), coverage.covered);
    try std.testing.expect(coverage.clean);
}

test "a ?? fallback on an optional export covers the site without a diagnostic" {
    const source =
        \\import { env } from "zttp:env";
        \\function handler(req) {
        \\  const name = env("NAME") ?? "anon";
        \\  return Response.text(name);
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 1), coverage.covered);
    try std.testing.expect(coverage.clean);
}

test "a ?? fallback does not cover a Result export" {
    // `??` answers an absent value. A Result never is absent, so the fallback
    // is not its failure path.
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const a = jwtVerify("t", "secret") ?? "x";
        \\  return Response.text("ok");
        \\}
    ;

    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 0), coverage.covered);
    try std.testing.expect(!coverage.clean);
}

const fetch_prefix =
    \\import { match } from "zttp:core";
    \\import { fetch } from "zttp:fetch";
    \\import { logInfo } from "zttp:log";
    \\import { routerMatch } from "zttp:router";
    \\function wrap(r) {
    \\  return r;
    \\}
    \\
;

const routed_tail =
    \\function getHealth(req) {
    \\  return Response.json({ healthy: true });
    \\}
    \\const routes = { "GET /data": getData, "GET /health": getHealth };
    \\function handler(req) {
    \\  const found = routerMatch(routes, req);
    \\  if (found === undefined) { return Response.text("not found", { status: 404 }); }
    \\  return found.handler(req);
    \\}
;

/// Fetch probes. The verdict is read from the unfiltered source, so a hidden
/// second `fetch` must make `clean` false through the unseen-call scan, and a
/// handler with every `fetch` checked must be clean.
const fetch_probes = [_]FaultProbe{
    .{ .name = "p1 one fetch, !res.ok returns 502", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p2 fetch with an init object", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data", { method: "POST", body: "x" });
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p3 fetch result never checked", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  return Response.text(res.body);
        \\}
    },
    .{ .name = "p4 two fetches, only the first checked", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  const b = fetch("https://api.example.com/b");
        \\  if (!a.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text(b.body);
        \\}
    },
    .{ .name = "p5 two fetches, both checked", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const b = fetch("https://api.example.com/b");
        \\  if (!b.ok) { return Response.text("b failed", { status: 503 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p6 !res.ok returns a 2xx fallback", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (!res.ok) { return Response.text("fallback", { status: 200 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7 !== 200 is the complement of ok", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status !== 200) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7b === 200 with the success branch first", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status === 200) { return Response.text("ok"); }
        \\  return Response.text("upstream failed", { status: 502 });
        \\}
    },
    .{ .name = "p7c a literal on the left", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (200 !== res.status) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7d >= 300 leaves 1xx on the success side", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status >= 300) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7e >= 400 leaves 3xx on the success side", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status >= 400) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7f === 404 alone is not a fork", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status === 404) { return Response.text("missing", { status: 404 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7g === 404 then !res.ok", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status === 404) { return Response.text("missing", { status: 404 }); }
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7h a status read into a const", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  const s = res.status;
        \\  if (s !== 200) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7i a sibling res keeps the fetch fork", .clean = true, .source = fetch_prefix ++
        \\function handler(req) {
        \\  if (req.method === "POST") {
        \\    const res = "sibling";
        \\    return Response.text(res);
        \\  }
        \\  if (req.method === "GET") {
        \\    const res = fetch("https://api.example.com/data");
        \\    if (res.status !== 200) { return Response.text("upstream failed", { status: 502 }); }
        \\    return Response.text("ok");
        \\  }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p7j a status test on a Result export", .clean = false, .source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (auth.status !== 200) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "p9 routed, the route function never checks its fetch", .clean = false, .source = fetch_prefix ++
        \\function getData(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  return Response.text(res.body);
        \\}
        \\
    ++ routed_tail },
    .{ .name = "p10 routed, the route function checks its fetch", .clean = true, .source = fetch_prefix ++
        \\function getData(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (!res.ok) { return Response.text("upstream failed", { status: 502 }); }
        \\  return Response.text(res.body);
        \\}
        \\
    ++ routed_tail },
    .{ .name = "f2 second fetch inline", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  return Response.text(fetch("https://api.example.com/b").body);
        \\}
    },
    .{ .name = "f3 second fetch in a helper", .clean = false, .source = fetch_prefix ++
        \\function load() {
        \\  const r = fetch("https://api.example.com/b");
        \\  return r;
        \\}
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const b = load();
        \\  return Response.json({ b: b });
        \\}
    },
    .{ .name = "f6 second fetch bound then matched", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const b = fetch("https://api.example.com/b");
        \\  return match(b.ok)
        \\    .with(true, () => Response.text("ok"))
        \\    .with(false, () => Response.text("b failed", { status: 502 }))
        \\    .exhaustive();
        \\}
    },
    .{ .name = "f12 second fetch as an argument", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const b = wrap(fetch("https://api.example.com/b"));
        \\  return Response.json({ b: b });
        \\}
    },
    .{ .name = "f14 second fetch in a branch that does not return", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  if (req.method === "POST") {
        \\    const b = fetch("https://api.example.com/b");
        \\    logInfo(b.body, {});
        \\  }
        \\  return Response.text("ok");
        \\}
    },
    .{ .name = "a fetch held in a const and called later", .clean = false, .source = fetch_prefix ++
        \\function handler(req) {
        \\  const a = fetch("https://api.example.com/a");
        \\  if (!a.ok) { return Response.text("a failed", { status: 502 }); }
        \\  const grab = fetch;
        \\  const b = grab("https://api.example.com/b");
        \\  return Response.json({ b: b });
        \\}
    },
};

test "a hidden or unchecked fetch never makes fault coverage true" {
    // The census must run every probe: a loop that skipped them would pass.
    try std.testing.expectEqual(@as(usize, 24), fetch_probes.len);
    var held: usize = 0;
    var blocked: usize = 0;
    var mismatched: usize = 0;
    for (fetch_probes) |probe| {
        const coverage = analyzeSourceFaultCoverage(std.testing.allocator, probe.source) catch |err| {
            std.debug.print("fetch probe '{s}' did not analyze: {s}\n", .{ probe.name, @errorName(err) });
            return err;
        };
        if (probe.clean != coverage.clean) {
            std.debug.print("fetch probe '{s}': expected clean={}, got clean={} ({d} of {d} sites, {d} unseen)\n", .{
                probe.name,              probe.clean,
                coverage.clean,          coverage.covered,
                coverage.total_failable, coverage.unseen_calls,
            });
            mismatched += 1;
        }
        if (probe.clean) held += 1 else blocked += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), mismatched);
    try std.testing.expectEqual(@as(usize, 10), held);
    try std.testing.expectEqual(@as(usize, 14), blocked);
}

test "a 2xx fallback on an upstream failure is covered and counted" {
    const fallback = try analyzeSourceFaultCoverage(std.testing.allocator, fetch_probes[5].source);
    const refused = try analyzeSourceFaultCoverage(std.testing.allocator, fetch_probes[0].source);
    // p6 answers the failed fetch with a 200. It stays covered and clean, and
    // the report counts it so a reader can see it.
    try std.testing.expect(fallback.clean);
    try std.testing.expectEqual(@as(u32, 1), fallback.upstream_fallback_sites);
    // p1 answers with a 502: no fallback.
    try std.testing.expect(refused.clean);
    try std.testing.expectEqual(@as(u32, 0), refused.upstream_fallback_sites);
}

test "a status test behind an && with an opaque conjunct can answer 2xx" {
    // A failed fetch with a false header test falls through to the 200. The
    // status test forks like `!res.ok`, so the report counts the fallback.
    const source = fetch_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/data");
        \\  if (res.status !== 200 && req.headers["x"] === "y") {
        \\    return Response.text("upstream failed", { status: 502 });
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(coverage.clean);
    try std.testing.expectEqual(@as(u32, 1), coverage.upstream_fallback_sites);
}

test "a critical failure with 2xx is a warning, not an upstream fallback" {
    const constraints = [_]Constraint{
        .{ .result_not_ok = .{ .module = "auth", .func = "jwtVerify", .returns = .result } },
    };
    const tests = [_]GeneratedTest{.{
        .name = "path 1 !result.ok",
        .method = "GET",
        .url = "/",
        .has_auth_header = false,
        .expected_status = .{ .known = 200 },
        .io_stubs = .empty,
        .constraints = &constraints,
    }};
    var checker = FaultCoverageChecker.init(std.testing.allocator, &tests);
    defer checker.deinit();
    try checker.analyze();
    const report = checker.getReport();
    try std.testing.expectEqual(@as(u32, 1), report.warning_count);
    try std.testing.expectEqual(@as(u32, 0), report.upstream_fallback_sites);
}

const and_prefix =
    \\import { jwtVerify } from "zttp:auth";
    \\import { fetch } from "zttp:fetch";
    \\
;

test "a failed check behind an && with an opaque conjunct can answer 2xx" {
    // The 401 is reached only when the header test is also true. A request
    // with a bad token and a false header test falls through to the 200.
    const source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok && req.headers["x"] === "y") {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(coverage.paths_exhaustive);
    try std.testing.expectEqual(@as(u32, 1), coverage.warning_count);
    try std.testing.expect(!coverage.clean);
}

test "the same hole with the opaque conjunct first also warns" {
    const source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (req.headers["x"] === "y" && !auth.ok) {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    // One path without the header never reads the result, and one path with it reads a failure.
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 2), coverage.warning_count);
    try std.testing.expect(!coverage.clean);
}

test "a second check inside an && can fail while the first passes" {
    // Three paths answer 200: a passes and b is not read, a passes and b fails, and a fails
    // and b passes.
    const source = and_prefix ++
        \\function handler(req) {
        \\  const a = jwtVerify("t1", "secret");
        \\  const b = jwtVerify("t2", "secret");
        \\  if (!a.ok && !b.ok) { return Response.text("both failed", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 3), coverage.warning_count);
    try std.testing.expect(!coverage.clean);
}

test "an upstream fallback behind an && is counted" {
    const source = and_prefix ++
        \\function handler(req) {
        \\  const res = fetch("https://api.example.com/a");
        \\  if (!res.ok && req.headers["x"] === "y") {
        \\    return Response.json({ error: "upstream" }, { status: 502 });
        \\  }
        \\  return Response.json({ a: res.body });
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(coverage.clean);
    try std.testing.expectEqual(@as(u32, 1), coverage.upstream_fallback_sites);
}

test "an && that guards no failable call leaves a covered handler clean" {
    const source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok) { return Response.json({ error: "unauthorized" }, { status: 401 }); }
        \\  if (req.headers["x"] === "y" && req.headers["z"] === "w") {
        \\    return Response.json({ error: "bad request" }, { status: 400 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expect(coverage.clean);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 1), coverage.covered);
    try std.testing.expectEqual(@as(u32, 0), coverage.warning_count);
}

test "a refusal guard with || or a negated && covers the failed check" {
    const or_source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!auth.ok || req.headers["x"] === "y") {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    const negated_source = and_prefix ++
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  if (!(auth.ok && req.headers["x"] === "y")) {
        \\    return Response.json({ error: "unauthorized" }, { status: 401 });
        \\  }
        \\  return Response.json({ data: "private" });
        \\}
    ;
    for ([_][]const u8{ or_source, negated_source }) |source| {
        const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
        try std.testing.expectEqual(@as(u32, 1), coverage.covered);
        try std.testing.expect(coverage.clean);
    }
}

test "a failable call used as an if condition is walked, so the guard is covered" {
    const webhook =
        \\import { verifyWebhookSignature } from "zttp:auth";
        \\function handler(req) {
        \\  if (!verifyWebhookSignature(req.body, "secret", "sig")) {
        \\    return Response.text("bad signature", { status: 401 });
        \\  }
        \\  return Response.text("ok");
        \\}
    ;
    const cache_set =
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req) {
        \\  if (!cacheSet("ns", "key", "value")) {
        \\    return Response.text("cache write failed", { status: 503 });
        \\  }
        \\  return Response.text("ok");
        \\}
    ;

    for ([_][]const u8{ webhook, cache_set }) |source| {
        const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
        try std.testing.expectEqual(@as(usize, 0), coverage.unseen_calls);
        try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
        try std.testing.expectEqual(@as(u32, 1), coverage.covered);
        try std.testing.expect(coverage.paths_exhaustive);
        try std.testing.expect(coverage.clean);
    }
}

test "a failable call that a conjunct condition tests is walked" {
    // Observed: each conjunct that tests the call gives it a stub constraint on
    // some path, so the checker counts it and the scan no longer lists it. This
    // holds for the call as the first conjunct and as a later one.
    const first =
        \\import { verifyWebhookSignature } from "zttp:auth";
        \\function handler(req) {
        \\  if (verifyWebhookSignature(req.body, "secret", "sig") && req.method === "POST") {
        \\    return Response.text("ok");
        \\  }
        \\  return Response.text("rejected", { status: 401 });
        \\}
    ;
    const later =
        \\import { verifyWebhookSignature } from "zttp:auth";
        \\function handler(req) {
        \\  if (req.method === "POST" && verifyWebhookSignature(req.body, "secret", "sig")) {
        \\    return Response.text("ok");
        \\  }
        \\  return Response.text("rejected", { status: 401 });
        \\}
    ;
    for ([_][]const u8{ first, later }) |source| {
        const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
        try std.testing.expectEqual(@as(usize, 0), coverage.unseen_calls);
        try std.testing.expectEqual(coverage.total_failable, coverage.covered);
    }
}

test "an assert with || that lets a failed check pass is not clean" {
    const source = and_prefix ++
        \\import { assert } from "zttp:core";
        \\function handler(req) {
        \\  const auth = jwtVerify("t", "secret");
        \\  assert(auth.ok || req.method === "POST");
        \\  return Response.json({ data: "private" });
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expect(!coverage.clean);
}

test "a failable call that an || can skip is not clean" {
    // A POST request answers 200 whatever the signature check would return.
    const source =
        \\import { verifyWebhookSignature } from "zttp:auth";
        \\function handler(req) {
        \\  if (req.method === "POST" || verifyWebhookSignature(req.body, "secret", "sig")) {
        \\    return Response.text("ok");
        \\  }
        \\  return Response.text("rejected", { status: 401 });
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(usize, 0), coverage.unseen_calls);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expect(!coverage.clean);
}

test "an explicit Result guard gives the failable call its failure path" {
    const source =
        \\import { jwtVerify } from "zttp:auth";
        \\function handler(req) {
        \\  const result = jwtVerify("t", "secret");
        \\  if (!result.ok) { return Response.text("unauthorized", { status: 401 }); }
        \\  return Response.text("ok");
        \\}
    ;
    const coverage = try analyzeSourceFaultCoverage(std.testing.allocator, source);
    try std.testing.expectEqual(@as(usize, 0), coverage.unseen_calls);
    try std.testing.expectEqual(@as(u32, 1), coverage.total_failable);
    try std.testing.expectEqual(@as(u32, 1), coverage.covered);
    try std.testing.expect(coverage.clean);
}

/// Random handlers for the property test below. Each handler calls two
/// verifiers first, then runs a random list of steps.
const RandomHandler = struct {
    rng: std.Random,
    arena: std.mem.Allocator,

    const Method = enum { GET, PUT, POST };

    const Inputs = struct {
        first_ok: bool,
        second_ok: bool,
        method: Method,
        path_matches: bool,
        header_matches: bool,
    };

    const Condition = union(enum) {
        first_ok,
        second_ok,
        is_put,
        is_not_put,
        is_post,
        path_matches,
        header_matches,
        not: *const Condition,
        both: [2]*const Condition,
        either: [2]*const Condition,

        fn holds(self: Condition, inputs: Inputs) bool {
            return switch (self) {
                .first_ok => inputs.first_ok,
                .second_ok => inputs.second_ok,
                .is_put => inputs.method == .PUT,
                .is_not_put => inputs.method != .PUT,
                .is_post => inputs.method == .POST,
                .path_matches => inputs.path_matches,
                .header_matches => inputs.header_matches,
                .not => |operand| !operand.holds(inputs),
                .both => |operands| operands[0].holds(inputs) and operands[1].holds(inputs),
                .either => |operands| operands[0].holds(inputs) or operands[1].holds(inputs),
            };
        }

        fn write(self: Condition, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (self) {
                .first_ok => try writer.writeAll("first"),
                .second_ok => try writer.writeAll("second"),
                .is_put => try writer.writeAll("(req.method === \"PUT\")"),
                .is_not_put => try writer.writeAll("(req.method !== \"PUT\")"),
                .is_post => try writer.writeAll("(req.method === \"POST\")"),
                .path_matches => try writer.writeAll("(req.path === \"/a\")"),
                .header_matches => try writer.writeAll("(req.headers[\"x-y\"] === \"y\")"),
                .not => |operand| {
                    try writer.writeByte('!');
                    try operand.write(writer);
                },
                .both, .either => |operands| {
                    try writer.writeByte('(');
                    try operands[0].write(writer);
                    try writer.writeAll(if (self == .both) " && " else " || ");
                    try operands[1].write(writer);
                    try writer.writeByte(')');
                },
            }
        }
    };

    const Step = union(enum) {
        answer: u16,
        assert: *const Condition,
        branch: struct { condition: *const Condition, then: []const Step, otherwise: []const Step },
    };

    /// The status that the handler answers, or null when the steps end first.
    fn answer(steps: []const Step, inputs: Inputs) ?u16 {
        for (steps) |step| switch (step) {
            .answer => |status| return status,
            .assert => |condition| if (!condition.holds(inputs)) return 500,
            .branch => |branch| {
                const taken = if (branch.condition.holds(inputs)) branch.then else branch.otherwise;
                if (answer(taken, inputs)) |status| return status;
            },
        };
        return null;
    }

    fn writeSteps(steps: []const Step, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (steps) |step| switch (step) {
            .answer => |status| try writer.print("return Response.text(\"a\", {{ status: {d} }});\n", .{status}),
            .assert => |condition| {
                try writer.writeAll("assert(");
                try condition.write(writer);
                try writer.writeAll(");\n");
            },
            .branch => |branch| {
                try writer.writeAll("if (");
                try branch.condition.write(writer);
                try writer.writeAll(") {\n");
                try writeSteps(branch.then, writer);
                try writer.writeAll("}");
                if (branch.otherwise.len > 0) {
                    try writer.writeAll(" else {\n");
                    try writeSteps(branch.otherwise, writer);
                    try writer.writeAll("}");
                }
                try writer.writeByte('\n');
            },
        };
    }

    fn randomCondition(self: RandomHandler, depth: u8) std.mem.Allocator.Error!*const Condition {
        const made = try self.arena.create(Condition);
        const roll = self.rng.uintLessThan(u8, 100);
        const leaves = [_]Condition{
            .first_ok, .first_ok,     .second_ok,      .is_put, .is_not_put,
            .is_post,  .path_matches, .header_matches,
        };
        made.* = if (depth == 0 or roll < 25)
            leaves[self.rng.uintLessThan(usize, leaves.len)]
        else if (roll < 45)
            .{ .not = try self.randomCondition(depth - 1) }
        else if (roll < 73)
            .{ .both = .{ try self.randomCondition(depth - 1), try self.randomCondition(depth - 1) } }
        else
            .{ .either = .{ try self.randomCondition(depth - 1), try self.randomCondition(depth - 1) } };
        return made;
    }

    fn randomAnswer(self: RandomHandler) Step {
        return .{ .answer = if (self.rng.uintLessThan(u8, 100) < 45) 200 else 401 };
    }

    /// The body of a branch: an answer, an assert, or a nested branch that can fall through.
    fn randomBody(self: RandomHandler) std.mem.Allocator.Error![]const Step {
        const roll = self.rng.uintLessThan(u8, 100);
        const nested: Step = .{ .branch = .{
            .condition = try self.randomCondition(1),
            .then = try self.arena.dupe(Step, &.{self.randomAnswer()}),
            .otherwise = &.{},
        } };
        if (roll < 15) return self.arena.dupe(Step, &.{nested});
        if (roll < 30) return self.arena.dupe(Step, &.{ nested, self.randomAnswer() });
        if (roll < 40) return self.arena.dupe(Step, &.{.{ .assert = try self.randomCondition(1) }});
        return self.arena.dupe(Step, &.{self.randomAnswer()});
    }

    fn randomSteps(self: RandomHandler) std.mem.Allocator.Error![]const Step {
        const made = try self.arena.alloc(Step, 2 + self.rng.uintLessThan(usize, 3));
        for (made[0 .. made.len - 1]) |*step| {
            step.* = if (self.rng.uintLessThan(u8, 100) < 12)
                .{ .assert = try self.randomCondition(2) }
            else
                .{ .branch = .{
                    .condition = try self.randomCondition(2),
                    .then = try self.randomBody(),
                    .otherwise = if (self.rng.uintLessThan(u8, 4) == 0) try self.randomBody() else &.{},
                } };
        }
        made[made.len - 1] = self.randomAnswer();
        return made;
    }
};

test "a random handler with proven fault coverage never answers 200 after a failed check" {
    const seed = 0x24A;
    const handlers = 1000;
    var prng = std.Random.DefaultPrng.init(seed);
    var proven: usize = 0;
    var refused: usize = 0;
    for (0..handlers) |index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const steps = try (RandomHandler{ .rng = prng.random(), .arena = arena.allocator() }).randomSteps();

        var source: std.Io.Writer.Allocating = .init(arena.allocator());
        try source.writer.writeAll(
            \\import { verifyWebhookSignature } from "zttp:auth";
            \\import { assert } from "zttp:core";
            \\function handler(req: Request): Response {
            \\const first = verifyWebhookSignature("body", "key", "a");
            \\const second = verifyWebhookSignature("body", "key", "b");
            \\
        );
        try RandomHandler.writeSteps(steps, &source.writer);
        try source.writer.writeAll("}\n");

        const coverage = try analyzeSourceFaultCoverage(arena.allocator(), source.written());
        if (!coverage.clean) {
            refused += 1;
            continue;
        }
        proven += 1;
        for ([_]bool{ false, true }) |first_ok| for ([_]bool{ false, true }) |second_ok| {
            if (first_ok and second_ok) continue;
            for (std.enums.values(RandomHandler.Method)) |method| for ([_]bool{ false, true }) |path_matches| for ([_]bool{ false, true }) |header_matches| {
                const inputs: RandomHandler.Inputs = .{
                    .first_ok = first_ok,
                    .second_ok = second_ok,
                    .method = method,
                    .path_matches = path_matches,
                    .header_matches = header_matches,
                };
                if (RandomHandler.answer(steps, inputs) != 200) continue;
                std.debug.print("seed {d}, handler {d}: proven, but it answers 200 for {any}\n{s}\n", .{ seed, index, inputs, source.written() });
                return error.FalseProof;
            };
        };
    }
    // A checker that proves nothing, or a generator that makes no refusal, would pass the loop.
    try std.testing.expect(proven >= 50);
    try std.testing.expect(refused >= 500);
}
