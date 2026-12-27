//! `zts-base` - the bottom of the zts module graph.
//!
//! Vocabulary and pure helpers that every other tier names and that name
//! nothing themselves. Each file here imports `std` and, at most, another file
//! of this tier, which is what makes the tier a leaf: `zts-contracts`, `zts` and
//! `zts-compiler` may all depend on it without any of them depending on each
//! other through it.
//!
//! Reach these through the module name, never by relative path. A file in a
//! higher module that writes `@import("json_utils.zig")` compiles a second copy
//! of it into that module, and the two copies' types are not interchangeable -
//! that is the failure the split exists to prevent, and
//! `zig build test-zts-layering` fails on it.
//!
//! Tier membership is recorded in `scripts/zts-tiers.allow`. See
//! pre-rebase:docs/archive/plans/2026-08-07-021-zts-three-module-split-plan.md.

/// Monotonic and wall clocks, and the platform shims around them.
pub const compat = @import("compat.zig");

/// Test double that fails one allocation and lets the others through.
pub const FailOnceAllocator = @import("tests/fail_once_allocator.zig").FailOnceAllocator;

/// JSON string escaping, hex output, and the small helpers every hand-written
/// JSON writer in this repository reached for.
pub const json_utils = @import("json_utils.zig");

/// Compile-time checks for copies between struct types.
pub const field_projection = @import("field_projection.zig");

/// The length-framed SHA-256 encoding that stored and pinned identities share.
pub const framed_hash = @import("framed_hash.zig");

/// Typed JSON reading: the wire structs and the parser that fills them.
pub const json_wire = @import("json_wire.zig");

/// Canonical HTTP reason phrases shared by response and wire paths.
pub const status_text = @import("status_text.zig");

/// The response header names that only the server may write.
pub const header_names = @import("header_names.zig");

/// Closed source-profile identifiers shared by contracts and compiler code.
pub const profile_identity = @import("profile_identity.zig");

/// The JavaScript global names the analyzer treats as known.
pub const known_globals = @import("known_globals.zig");

/// The ambient type names that the parser-tier name check admits.
pub const known_types = @import("known_types.zig");

/// The capability enum a virtual module declares, and its canonical hash.
pub const module_authorization = @import("module_authorization.zig");

/// Callback-free module metadata shared by SDK declarations and analyzers.
pub const module_descriptors = @import("zttp-sdk").descriptors;

/// Which `Context.module_state` slot each subsystem owns.
pub const module_slots = @import("module_slots.zig");

/// Virtual module specifier syntax: `zttp:` and `zttp-ext:`, and the separator
/// for a namespaced export.
pub const module_specifier = @import("module_specifier.zig");

/// The canonical egress endpoint - `scheme://host:port` - and the resolved
/// address scopes a connection may land in.
pub const endpoint = @import("endpoint.zig");

/// The canonical guard identifier - an environment key, cache namespace, or
/// SQL query name - as the policy holds it.
pub const identifier = @import("identifier.zig");

/// The supported guard surface: which virtual-module export arguments the
/// consumer can carry as residual obligations.
pub const guard_catalog = @import("guard_catalog.zig");

/// Whether a request path matches a route pattern, parameter segments included.
pub const route_match = @import("route_match.zig");

/// The schema keywords `zttp:validate` compiles, for the build-time check of
/// a call that names a schema it would refuse (M4 T7, ZTS514).
pub const validate_keywords = @import("validate_keywords.zig");

test {
    @import("std").testing.refAllDecls(@This());
}

pub const source_diagnostics = @import("source_diagnostics.zig");
pub const source_line = @import("source_line.zig");
