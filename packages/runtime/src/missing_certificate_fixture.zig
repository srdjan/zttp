//! Test-only writer for one packaged-startup refusal fixture.
//!
//! The input must be an unsigned artifact with a certificate. The output keeps
//! every loaded section except that certificate. Production activation must
//! refuse the output before it creates a handler pool.

const std = @import("std");
const self_extract = @import("self_extract.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.process.fatal("usage: missing-certificate-fixture SOURCE OUTPUT", .{});
    }

    const source_path = args[1];
    const output_path = args[2];
    if (std.mem.eql(u8, source_path, output_path)) {
        std.process.fatal("source and output must be different paths", .{});
    }

    const source_path_z = try allocator.dupeSentinel(u8, source_path, 0);
    defer allocator.free(source_path_z);
    var payload = (try self_extract.detectPath(allocator, source_path_z)) orelse
        std.process.fatal("source is not a packaged artifact", .{});
    defer payload.deinit(allocator);

    if (payload.certificate == null) {
        std.process.fatal("source artifact has no certificate", .{});
    }
    if (payload.attestation_jws != null) {
        std.process.fatal("source artifact must be unsigned", .{});
    }
    if (payload.contract_json == null or payload.policy_section == null) {
        std.process.fatal("source artifact lacks a required legitimate section", .{});
    }

    try self_extract.create(allocator, source_path, output_path, .{
        .bytecode = payload.bytecode,
        .dep_bytecodes = payload.dep_bytecodes,
        .contract_json = payload.contract_json,
        .policy = &payload.policy,
        .policy_section = payload.policy_section,
        .certificate = null,
    });
}
