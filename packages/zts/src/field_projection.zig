const std = @import("std");

/// One field that a coverage check leaves out of the field-by-field copy.
/// The reason states why the copy does not carry the field.
pub const Exclusion = struct {
    name: []const u8,
    reason: []const u8,
};

pub fn isExcluded(comptime excluded: []const Exclusion, comptime name: []const u8) bool {
    for (excluded) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

/// Return the first problem in the field mapping from `Source` to `Target`, or null.
/// Every source field is excluded or has a target field of the same type.
/// Every target field is excluded or has a source field of the same type.
/// Each exclusion names a field that exists on its own side and has a reason.
fn coverageProblem(
    comptime Source: type,
    comptime Target: type,
    comptime source_excluded: []const Exclusion,
    comptime target_excluded: []const Exclusion,
) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    const names = @typeName(Source) ++ " -> " ++ @typeName(Target);
    for (source_excluded) |entry| {
        if (!@hasField(Source, entry.name)) return names ++ ": source exclusion names no field: " ++ entry.name;
        if (entry.reason.len == 0) return names ++ ": source exclusion has no reason: " ++ entry.name;
    }
    for (target_excluded) |entry| {
        if (!@hasField(Target, entry.name)) return names ++ ": target exclusion names no field: " ++ entry.name;
        if (entry.reason.len == 0) return names ++ ": target exclusion has no reason: " ++ entry.name;
    }
    for (@typeInfo(Source).@"struct".field_names) |field| {
        if (isExcluded(source_excluded, field)) continue;
        if (!@hasField(Target, field) or isExcluded(target_excluded, field))
            return names ++ ": unclassified source field: " ++ field;
        if (@FieldType(Target, field) != @FieldType(Source, field))
            return names ++ ": field type differs: " ++ field;
    }
    for (@typeInfo(Target).@"struct".field_names) |field| {
        if (isExcluded(target_excluded, field)) continue;
        if (!@hasField(Source, field) or isExcluded(source_excluded, field))
            return names ++ ": unclassified target field: " ++ field;
    }
    return null;
}

pub fn requireCoverage(
    comptime Source: type,
    comptime Target: type,
    comptime source_excluded: []const Exclusion,
    comptime target_excluded: []const Exclusion,
) void {
    if (coverageProblem(Source, Target, source_excluded, target_excluded)) |problem| @compileError(problem);
}

test "field projection refuses unclassified fields, type changes, and bad exclusions" {
    const Source = struct { name: []const u8, wrapped: u8, added: bool };
    const Target = struct { name: []const u8, built: u8 };
    const Retyped = struct { name: u32, built: u8 };
    const Same = struct { name: []const u8 };
    const src_excl = [_]Exclusion{.{ .name = "wrapped", .reason = "test" }};
    const tgt_excl = [_]Exclusion{.{ .name = "built", .reason = "test" }};
    const added_excl = [_]Exclusion{.{ .name = "added", .reason = "test" }};
    const absent = [_]Exclusion{.{ .name = "absent", .reason = "test" }};
    const no_reason = [_]Exclusion{.{ .name = "wrapped", .reason = "" }};
    const both = src_excl ++ added_excl;

    try std.testing.expect(comptime coverageProblem(Source, Target, &both, &tgt_excl) == null);
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Source, Target, &src_excl, &tgt_excl).?, "unclassified source field: added"));
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Same, Source, &.{}, &.{}).?, "unclassified target field: wrapped"));
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Source, Retyped, &both, &tgt_excl).?, "field type differs: name"));
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Source, Target, &(both ++ absent), &tgt_excl).?, "source exclusion names no field: absent"));
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Source, Target, &both, &(tgt_excl ++ absent)).?, "target exclusion names no field: absent"));
    try std.testing.expect(comptime std.mem.endsWith(u8, coverageProblem(Source, Target, &(added_excl ++ no_reason), &tgt_excl).?, "source exclusion has no reason: wrapped"));
}
