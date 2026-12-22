//! Test root for `zig build test-expert-mlx-e2e`. The test lives in `eval/`,
//! and a module root must stay in `src/` so its relative imports reach the
//! expert app.

comptime {
    _ = @import("eval/mlx_e2e_test.zig");
}
