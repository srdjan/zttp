//! The serve check of a source handler.
//!
//! The developer CLI supplies the full analyzer, which runs the check of
//! `zttp check`. The minimal deployed runtime refuses a source handler,
//! because it cannot check it.

const feature_options = @import("runtime_feature_options");

const analyzer = if (feature_options.enable_live_reload)
    @import("serve_policy_analyzer.zig")
else
    @import("serve_policy_unavailable.zig");

pub const types = @import("serve_policy_types.zig");
pub const CheckedServe = types.CheckedServe;
pub const ServeSource = types.ServeSource;
pub const Report = types.Report;

pub const checkServeSource = analyzer.checkServeSource;
