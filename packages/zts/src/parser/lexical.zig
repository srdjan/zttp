//! Byte rules shared by the tokenizer and the type syntax scanners.

const std = @import("std");

pub fn isIdentifierStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$';
}

pub fn isIdentifierContinue(byte: u8) bool {
    return isIdentifierStart(byte) or std.ascii.isDigit(byte);
}

pub fn isNameText(text: []const u8) bool {
    if (text.len == 0 or !isIdentifierStart(text[0])) return false;
    for (text[1..]) |byte| if (!isIdentifierContinue(byte)) return false;
    return true;
}

pub fn isTypeWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

pub fn skipTypeWhitespace(source: []const u8, start: u32) u32 {
    var pos: usize = @min(@as(usize, start), source.len);
    while (pos < source.len and isTypeWhitespace(source[pos])) pos += 1;
    return @intCast(pos);
}

pub fn containsOnlyTypeWhitespace(source: []const u8, start: u32, end: u32) bool {
    const first = @min(@as(usize, start), source.len);
    const last = @min(@as(usize, end), source.len);
    if (first > last) return false;
    for (source[first..last]) |byte| if (!isTypeWhitespace(byte)) return false;
    return true;
}

pub fn trimWhitespaceEnd(source: []const u8, start: u32, end: u32) u32 {
    var result = @min(@as(usize, end), source.len);
    const first = @min(@as(usize, start), result);
    while (result > first and isTypeWhitespace(source[result - 1])) result -= 1;
    return @intCast(result);
}

const Comment = union(enum) {
    line: usize,
    block: usize,
    unterminated_block: usize,
};

/// The unfinished block result is the offset where a closing pair no longer fits.
pub fn scanComment(source: []const u8, start: usize) ?Comment {
    if (start + 1 >= source.len or source[start] != '/') return null;
    const pos = start + 2;
    switch (source[start + 1]) {
        '/' => return .{ .line = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len },
        '*' => if (std.mem.findPos(u8, source, pos, "*/")) |close|
            return .{ .block = close + 2 }
        else
            return .{ .unterminated_block = @max(pos, source.len - 1) },
        else => return null,
    }
}

const TriviaMode = enum { type_syntax, admission };

pub fn skipTrivia(source: []const u8, start: usize, end: usize, comptime mode: TriviaMode) usize {
    var pos = start;
    while (pos < end) {
        const byte = source[pos];
        if (if (mode == .type_syntax) isTypeWhitespace(byte) else std.ascii.isWhitespace(byte)) {
            pos += 1;
            continue;
        }
        switch (scanComment(source[0..end], pos) orelse break) {
            .line, .block => |after| pos = after,
            .unterminated_block => return if (mode == .type_syntax) pos else end,
        }
    }
    return pos;
}

pub const QuoteMode = enum { single_line, raw, template };

pub const QuotedText = struct {
    offset: usize,
    kind: enum { delimiter, line_feed, interpolation, bound },
    has_escape: bool = false,
    line_breaks: usize = 0,
    line_start: usize = 0,

    pub fn after(self: QuotedText) usize {
        return self.offset + switch (self.kind) {
            .delimiter => @as(usize, 1),
            .interpolation => 2,
            .line_feed, .bound => 0,
        };
    }
};

/// Scan from the first content byte and stop before the next delimiter or bound.
pub fn scanQuotedText(source: []const u8, start: usize, delimiter: u8, comptime mode: QuoteMode) QuotedText {
    var pos = start;
    var text: QuotedText = .{ .offset = start, .kind = .bound };
    while (pos < source.len) : (pos += 1) {
        const byte = source[pos];
        if (byte == delimiter) {
            text.kind = .delimiter;
            break;
        }
        if (mode == .single_line and byte == '\n') {
            text.kind = .line_feed;
            break;
        }
        if (pos + 1 < source.len) {
            if (byte == '\\') {
                text.has_escape = true;
                pos += 1;
            } else if (mode == .template and byte == '$' and source[pos + 1] == '{') {
                text.kind = .interpolation;
                break;
            }
        }
        if (mode == .template and source[pos] == '\n') {
            text.line_breaks += 1;
            text.line_start = pos + 1;
        }
    }
    text.offset = pos;
    return text;
}
