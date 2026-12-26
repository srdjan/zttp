//! The failure list that the report of a probe gate keeps, over the gate's own
//! failure kinds. A report has an `arena` and a `failures` list of `Failure`.

const std = @import("std");

pub fn Failure(comptime Kind: type) type {
    return struct {
        kind: Kind,
        path: []const u8,
        detail: []const u8,
    };
}

/// The methods that a report type takes as its own declarations.
pub fn Methods(comptime Report: type, comptime Kind: type) type {
    return struct {
        pub fn has(self: *const Report, kind: Kind) bool {
            for (self.failures.items) |failure| {
                if (failure.kind == kind) return true;
            }
            return false;
        }

        pub fn add(self: *Report, kind: Kind, path: []const u8, comptime fmt: []const u8, args: anytype) !void {
            const a = self.arena.allocator();
            try self.failures.append(a, .{
                .kind = kind,
                .path = try a.dupe(u8, path),
                .detail = try a.print(fmt, args),
            });
        }

        /// For a gate's own probes: the report must hold `kind`.
        pub fn expect(self: *const Report, kind: Kind) !void {
            if (has(self, kind)) return;
            printFailures(self);
            std.debug.print("expected [{s}] and did not find it\n", .{@tagName(kind)});
            return error.ProbeNotRejected;
        }

        /// Like `expect`, and the failure must be about `path`, so a probe
        /// cannot pass on a failure that came from somewhere else.
        pub fn expectAt(self: *const Report, kind: Kind, path: []const u8) !void {
            for (self.failures.items) |failure| {
                if (failure.kind == kind and std.mem.eql(u8, failure.path, path)) return;
            }
            printFailures(self);
            std.debug.print("expected [{s}] at {s} and did not find it\n", .{ @tagName(kind), path });
            return error.ProbeNotRejected;
        }

        fn printFailures(self: *const Report) void {
            for (self.failures.items) |failure| {
                std.debug.print("got [{s}] {s}: {s}\n", .{ @tagName(failure.kind), failure.path, failure.detail });
            }
        }
    };
}
