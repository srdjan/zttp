//! Expression types inferred by BoolChecker.

const std = @import("std");

pub const ExprType = enum(u8) {
    boolean, // true/false, comparisons, !(bool), &&/|| of bools
    number, // int/float literals, arithmetic, bitwise, unary -/+/~
    string, // string/template literals, typeof
    undefined, // undefined literal
    object, // object/array literals
    function, // function/arrow expressions
    unknown, // cannot determine statically (params, fn calls, let vars, property access)
    // Optional variants: T | undefined
    optional_string, // e.g. env(), parseBearer(), cacheGet()
    optional_object, // e.g. routerMatch()

    /// Returns true if this type is known to never be undefined.
    pub fn isNonNullable(self: ExprType) bool {
        return switch (self) {
            .boolean, .number, .string, .object, .function => true,
            else => false,
        };
    }

    /// Remove optionality from a type: optional_string -> string, etc.
    /// Returns .unknown for types that are purely undefined.
    pub fn removeNullish(self: ExprType) ExprType {
        return switch (self) {
            .optional_string => .string,
            .optional_object => .object,
            .undefined => .unknown,
            else => self,
        };
    }
};

test "ExprType optionality queries" {
    try std.testing.expect(ExprType.string.isNonNullable());
    try std.testing.expect(!ExprType.optional_string.isNonNullable());
    try std.testing.expect(!ExprType.undefined.isNonNullable());

    try std.testing.expectEqual(ExprType.string, ExprType.optional_string.removeNullish());
    try std.testing.expectEqual(ExprType.object, ExprType.optional_object.removeNullish());
    try std.testing.expectEqual(ExprType.unknown, ExprType.undefined.removeNullish());
    try std.testing.expectEqual(ExprType.number, ExprType.number.removeNullish());
}
