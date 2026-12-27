//! The typed block header of a heap value

const std = @import("std");

/// Memory block tags (4-bit)
pub const MemTag = enum(u4) {
    free = 0,
    object = 1,
    float64 = 2,
    string = 3,
    function_bytecode = 4,
    value_array = 5,
    byte_array = 6,
    varref = 7,
    symbol = 8,
    // 9 reserved: was the rope node. Keep the value out of reuse.
    string_slice = 10, // Zero-copy slice referencing parent string
    // 11-15 reserved for future use
};

/// Memory block header (packed for minimal overhead)
pub const MemBlockHeader = packed struct(u32) {
    gc_mark: bool = false,
    tag: MemTag,
    // Size in words (for variable-size blocks) - u26 supports up to 512MB objects
    size_words: u26 = 0,
    // Padding to keep the header exactly u32. Was is_remembered, a write
    // barrier bit that nothing ever read or wrote.
    _reserved: u1 = 0,

    pub fn init(tag: MemTag, size_bytes: usize) MemBlockHeader {
        const words = (size_bytes + 7) / 8;
        // size_words is u26 (max ~512MB). A larger object would silently wrap
        // in ReleaseFast (corrupting the size) or panic in safe builds; make it
        // a deterministic, clearly-labelled panic in every build mode instead.
        if (words > std.math.maxInt(u26)) {
            @panic("MemBlockHeader: object exceeds the 512MB single-object size limit");
        }
        return .{
            .tag = tag,
            .size_words = @intCast(words),
        };
    }

    pub fn sizeBytes(self: MemBlockHeader) usize {
        return @as(usize, self.size_words) * 8;
    }
};

test "MemBlockHeader encoding" {
    const header = MemBlockHeader.init(.object, 64);
    try std.testing.expectEqual(MemTag.object, header.tag);
    try std.testing.expect(!header.gc_mark);
    try std.testing.expectEqual(@as(usize, 64), header.sizeBytes());
}

test "MemBlockHeader sizeBytes" {
    // Size is rounded up to 8-byte words: (100 + 7) / 8 = 13 words * 8 = 104
    const header = MemBlockHeader.init(.object, 100);
    try std.testing.expectEqual(@as(usize, 104), header.sizeBytes());
}
