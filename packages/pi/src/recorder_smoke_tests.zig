//! Test root for `zig build test-recorder-smoke`. The test lives in `eval/`,
//! and a module root must stay in `src/` so its relative imports reach the
//! providers.

comptime {
    _ = @import("eval/recorder_smoke_tests.zig");
}
