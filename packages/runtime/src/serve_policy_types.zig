const std = @import("std");
const zts = @import("zts");
const CheckedSource = @import("checked_source.zig").CheckedSource;
const ImportSet = @import("checked_source.zig").ImportSet;
const execution_spec = @import("execution_spec.zig");

/// What a serve command asks the check to read. A source file is named by its
/// path, and the check reads it once. Every other handler already holds its
/// bytes or its bytecode.
pub const ServeSource = union(enum) {
    entry_file: []const u8,
    handler: execution_spec.HandlerSource,
};

/// Where the check prints a refusal.
pub const Report = enum {
    /// The proof card of `zttp check`.
    proof_card,
    /// The "Pre-test check failed" heading and its sections, for `zttp test`.
    pre_test,
};

/// What one analyzer run accepted. Every field owns its storage. The contract
/// and the policy stay together until the runtime pool has copied the projected
/// policy into a generation.
pub const CheckedServe = struct {
    /// The entry bytes that the check read. Set for a source file only.
    source: ?CheckedSource = null,
    /// The local imports that the check read, for a file and for `-e`. Runtimes
    /// of this command build from these bytes (`RuntimeConfig.imports`).
    imports: ImportSet = .{},
    /// The contract that the check built. Null when the handler is not a file.
    contract: ?zts.HandlerContract = null,
    /// The project policy that the check accepted, when the project has one.
    policy: ?zts.HandlerPolicy = null,
    /// The per-property reasoning of the check, for the watch HUD.
    proof_trace_json: ?[]u8 = null,
    /// How long the check ran.
    check_ms: u64 = 0,

    pub fn deinit(self: *CheckedServe, allocator: std.mem.Allocator) void {
        if (self.source) |*source| source.deinit(allocator);
        self.imports.deinit(allocator);
        if (self.contract) |*contract| contract.deinit(allocator);
        if (self.policy) |*policy| policy.deinit(allocator);
        if (self.proof_trace_json) |trace| allocator.free(trace);
        self.* = undefined;
    }
};
