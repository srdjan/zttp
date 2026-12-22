//! Test root for `zig build test-standin`. The tests live in `eval/`, and a
//! module root must stay in `src/` so its relative imports reach the loop.

comptime {
    _ = @import("eval/standin_tests.zig");
}
