//! Shared property goal driveability classification.
//!
//! Goal checks and repair plans can only target properties that the counterexample solver
//! models. Other compiler-computed properties are still useful state, but
//! they are structural facts today rather than goal-check / repair-plan goals.

const std = @import("std");
const zts = @import("zts");
const ui_payload = @import("ui_payload.zig");

const counterexample = zts.counterexample;

/// The properties that goal checks and repair plans accept as goals.
///
/// The bound is what the counterexample solver models, not what the compiler
/// computes: a goal needs a falsifying input to aim at. All five members of
/// `PropertyTag` qualify - each has an attack input and the solver builds
/// witnesses for it - so this list is the full set rather than a subset chosen
/// for convenience.
pub const supported_goals = [_]counterexample.PropertyTag{
    .no_secret_leakage,
    .no_credential_leakage,
    .injection_safe,
    .input_validated,
    .pii_contained,
};

test "every modelled property is driveable" {
    // The solver and the goal set must not drift: a property the solver can
    // falsify but the goal set refuses is capability left on the floor,
    // and the reverse would aim a goal check at a goal with no counterexample to
    // work from.
    for (std.enums.values(counterexample.PropertyTag)) |tag| {
        var found = false;
        for (supported_goals) |supported| {
            if (tag == supported) found = true;
        }
        try std.testing.expect(found);
    }
}

pub const Driveability = enum {
    goal_driveable,
    structural,
    unknown,

    pub fn label(self: Driveability) []const u8 {
        return switch (self) {
            .goal_driveable => "goal",
            .structural => "struct",
            .unknown => "unknown",
        };
    }
};

pub fn parseDriveableGoal(name: []const u8) ?counterexample.PropertyTag {
    const tag = std.meta.stringToEnum(counterexample.PropertyTag, name) orelse return null;
    for (supported_goals) |supported| {
        if (tag == supported) return tag;
    }
    return null;
}

pub fn classify(name: []const u8) Driveability {
    if (parseDriveableGoal(name) != null) return .goal_driveable;
    if (boolPropertyIndexOf(name) != null) return .structural;
    return .unknown;
}

pub fn isStructural(name: []const u8) bool {
    return classify(name) == .structural;
}

pub const bool_property_count: usize = blk: {
    var count: usize = 0;
    for (@typeInfo(ui_payload.PropertiesSnapshot).@"struct".field_names) |field| {
        if (@FieldType(ui_payload.PropertiesSnapshot, field) == bool) count += 1;
    }
    break :blk count;
};

pub fn boolPropertyIndexOf(name: []const u8) ?usize {
    var current: usize = 0;
    inline for (@typeInfo(ui_payload.PropertiesSnapshot).@"struct".field_names) |field| {
        if (@FieldType(ui_payload.PropertiesSnapshot, field) == bool) {
            if (std.mem.eql(u8, field, name)) return current;
            current += 1;
        }
    }
    return null;
}

const testing = std.testing;

test "solver-backed property tags are goal-driveable" {
    for (supported_goals) |goal| {
        try testing.expectEqual(Driveability.goal_driveable, classify(@tagName(goal)));
        try testing.expectEqual(goal, parseDriveableGoal(@tagName(goal)).?);
    }
}

test "compiler-only boolean properties are structural" {
    try testing.expectEqual(Driveability.structural, classify("pure"));
    try testing.expectEqual(Driveability.structural, classify("retry_safe"));
    try testing.expectEqual(Driveability.structural, classify("deterministic"));
    try testing.expect(isStructural("pure"));
    // `input_validated` and `pii_contained` moved from structural to driveable:
    // the solver models both, so goal checks can aim at them.
    try testing.expectEqual(Driveability.goal_driveable, classify("input_validated"));
    try testing.expectEqual(Driveability.goal_driveable, classify("pii_contained"));
}

test "unknown or non-boolean properties are not driveable" {
    try testing.expectEqual(Driveability.unknown, classify("totally_not_a_property"));
    try testing.expectEqual(Driveability.unknown, classify("max_io_depth"));
}
