//! Focused offline test root for full-flow simulator behavior.

comptime {
    _ = @import("eval/simulator/artifact.zig");
    _ = @import("eval/simulator/artifact_test.zig");
    _ = @import("eval/simulator/model_client_test.zig");
    _ = @import("eval/simulator/runner_test.zig");
    _ = @import("eval/simulator/recording_storage_test.zig");
    _ = @import("eval/simulator/recorder_test.zig");
    _ = @import("eval/simulator/workspace.zig");
}
