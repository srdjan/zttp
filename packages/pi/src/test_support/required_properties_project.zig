//! A project whose `zttp.json` requires `read_only` and whose handler writes
//! to the cache, so `zttp check` refuses it with ZTS000 (the `step4-probe2`
//! shape of the check-and-run plan).

const std = @import("std");
const IsolatedTmp = @import("tmp.zig").IsolatedTmp;

/// The refusal text that every check surface must show for this project.
pub const refusal = "zttp.json requiredProperties requires properties that the handler does not prove: read_only";

pub fn write(allocator: std.mem.Allocator, tmp: *const IsolatedTmp) !void {
    try tmp.writeFile(allocator, "zttp.json", "{ \"entry\": \"src/handler.ts\", \"requiredProperties\": [\"read_only\"] }\n");
    try tmp.writeFile(allocator, "src/handler.ts",
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req: Request): Proof<Response, "cost_bounded"> {
        \\  const stored = cacheSet("ns", "k", "v", 60);
        \\  return Response.text(stored ? "yes" : "none");
        \\}
        \\
    );
}
