//! Error handling for the JavaScript parser
//!
//! Provides structured error collection with source locations
//! for better error messages and multi-error reporting.

const std = @import("std");
const token = @import("token.zig");
const source_line = @import("zts-base").source_line;

pub const SourceLocation = token.SourceLocation;
pub const Token = token.Token;

/// Parse error kinds
pub const ErrorKind = enum {
    // Lexical errors
    unexpected_character,
    unterminated_string,
    unterminated_template,
    unterminated_regex,
    unterminated_comment,
    invalid_number,
    invalid_escape_sequence,
    invalid_unicode_escape,
    /// A backslash before a real newline inside a string literal. Not an
    /// invalid escape: the escape set is closed and this is a string spanning
    /// a line, which the repair joins rather than respells.
    string_line_continuation,
    /// A byte outside ASCII inside an identifier. Reported once for the run,
    /// because the alternative is one diagnostic per byte of one character.
    non_ascii_identifier,
    /// A statement with no `;`. Spec 5.5 mandates no automatic semicolon
    /// insertion, so termination is written rather than inferred.
    missing_semicolon,
    /// A `default` arm that is not the last arm of a `match`, or a second
    /// `default`. Spec 5.5 grammar is `MatchArm+ [DefaultArm]`, and the code
    /// generator tests arms in order and takes `default` last, so a `when`
    /// written after `default` could never be what the author meant.
    misplaced_default_arm,

    // Syntax errors
    unexpected_token,
    expected_token,
    expected_expression,
    expected_statement,
    expected_identifier,
    expected_property_name,
    unexpected_eof,
    invalid_assignment_target,
    invalid_destructuring,
    duplicate_parameter,
    /// A key of an object literal that an earlier key of the same literal
    /// already names. The runtime keeps the last value and the contract
    /// builder reads the first, so the profile refuses the second key.
    duplicate_key,

    // Semantic errors
    duplicate_binding,
    undeclared_variable,
    const_without_initializer,
    const_assignment,
    reserved_word_name,
    parameter_assignment,
    shadowed_binding,
    statement_body_not_block,
    local_function_declaration,
    arrow_outside_call_argument,
    captured_binding_write,
    top_level_statement,
    invalid_break,
    invalid_continue,
    invalid_return,
    invalid_yield,
    invalid_await,
    invalid_super,
    too_many_parameters,
    too_many_locals,
    too_many_upvalues,
    too_many_constants,
    jump_too_large,
    nesting_too_deep,

    // Module errors
    invalid_import,
    invalid_export,
    duplicate_export,

    // Unsupported features
    unsupported_feature,
    type_assertion,

    // Name resolution
    undeclared_type_name,
    /// An `import type` names a type that the module does not export.
    unexported_type_import,
    /// A reference to a type that the module declares has the wrong number of type arguments.
    type_argument_count,
};

/// A single parse error
pub const ParseError = struct {
    kind: ErrorKind,
    location: SourceLocation,
    message: []const u8,
    token_text: ?[]const u8,
    expected: ?[]const u8,
    /// What to write instead, when the parser knows. JSON reports it as the
    /// diagnostic's `suggestion`; `expected` fills that field otherwise.
    suggestion: ?[]const u8 = null,

    /// Format error for display
    pub fn format(
        self: ParseError,
        source: []const u8,
        writer: anytype,
    ) !void {
        // Error header
        try writer.print("error: {s}\n", .{self.message});

        // Location
        try writer.print("  --> {}:{}\n", .{ self.location.line, self.location.column });

        // Source context
        if (self.getSourceLine(source)) |line| {
            try writer.print("   |\n", .{});
            try writer.print("{d: >3} | {s}\n", .{ self.location.line, line });
            try writer.print("   | ", .{});

            // Underline
            var col: u32 = 1;
            while (col < self.location.column) : (col += 1) {
                try writer.writeByte(' ');
            }
            try writer.writeAll("^\n");
        }

        // Additional context
        if (self.expected) |exp| {
            try writer.print("   = expected: {s}\n", .{exp});
        }
        if (self.token_text) |txt| {
            try writer.print("   = found: '{s}'\n", .{txt});
        }
    }

    fn getSourceLine(self: ParseError, source: []const u8) ?[]const u8 {
        return source_line.get(source, self.location.line);
    }
};

/// Error collector that accumulates multiple errors
pub const ErrorList = struct {
    errors: std.ArrayList(ParseError),
    allocator: std.mem.Allocator,
    source: []const u8,
    max_errors: usize,
    panic_mode: bool,
    /// Set when errors could not be recorded due to allocation failure
    errors_truncated: bool,
    /// Messages the list formatted for its own errors. `message` borrows from
    /// here, so these live until `deinit`.
    owned_messages: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, source: []const u8) ErrorList {
        return .{
            .errors = .empty,
            .allocator = allocator,
            .source = source,
            .max_errors = 20, // Stop after 20 errors
            .panic_mode = false,
            .errors_truncated = false,
        };
    }

    pub fn deinit(self: *ErrorList) void {
        for (self.owned_messages.items) |message| self.allocator.free(message);
        self.owned_messages.deinit(self.allocator);
        self.errors.deinit(self.allocator);
    }

    /// True when an error is already recorded at byte `offset`. One fault gets
    /// one report: a second diagnostic at the same offset restates the first
    /// (the stripper once named one `any` twice), and the first is the one
    /// that carries the cause.
    fn recordedAt(self: *const ErrorList, offset: u32) bool {
        for (self.errors.items) |recorded| {
            if (recorded.location.offset == offset) return true;
        }
        return false;
    }

    /// The fixed help for a kind whose sites do not each write their own. A string
    /// never names the source text, which can carry a secret.
    fn defaultSuggestion(kind: ErrorKind) ?[]const u8 {
        return switch (kind) {
            .unexpected_token => "Write a complete expression or statement at this position.",
            .invalid_number => "Write decimal digits, or 0x with digits. Use no underscore, no leading zero, and a digit before the point. Give an exponent a digit.",
            .invalid_escape_sequence => "Replace the escape with a supported one, or remove the backslash.",
            .string_line_continuation => "Join the string onto one line, or write the newline as \\n.",
            .missing_semicolon => "Add a semicolon at the end of the statement.",
            .invalid_await => "Remove await. Handlers run synchronously, so call the function directly.",
            .duplicate_parameter, .duplicate_binding, .shadowed_binding => "Write a different name.",
            .invalid_assignment_target => "Assign to a declared name, member path, or index without parentheses, calls, or `?.`.",
            .const_without_initializer => "Give the declaration an initializer, such as `const x = value;`.",
            .invalid_break => "Remove `break`, or move it inside a `for...of` loop.",
            .invalid_continue => "Remove `continue`, or move it inside a `for...of` loop.",
            .const_assignment => "Declare the name with `let`, or bind the new value to a new name.",
            .reserved_word_name => "Write another name. A reserved word stays valid as a record key and after a dot.",
            .parameter_assignment => "Bind the new value to a new `const`.",
            .statement_body_not_block => "Write the body as a block, such as `if (c) { g(); }`.",
            .local_function_declaration => "Move the function to module level.",
            .arrow_outside_call_argument => "Write a module-level `function`, or pass the arrow directly as a call argument.",
            .captured_binding_write => "Return the value from the callback, or build the result with `for...of` in the enclosing function.",
            .top_level_statement => "Move the statement into a function, or call `schemaCompile` or `sql` with literal arguments.",
            else => null,
        };
    }

    /// Add an error
    pub fn addError(
        self: *ErrorList,
        kind: ErrorKind,
        loc: SourceLocation,
        message: []const u8,
    ) void {
        if (self.panic_mode) return; // Don't accumulate in panic mode
        if (self.errors.items.len >= self.max_errors) return;
        if (self.recordedAt(loc.offset)) return;

        self.errors.append(self.allocator, .{
            .kind = kind,
            .location = loc,
            .message = message,
            .token_text = null,
            .expected = null,
            .suggestion = defaultSuggestion(kind),
        }) catch {
            self.errors_truncated = true;
        };
    }

    /// Add an error whose message names a value, such as a code point. The list
    /// formats and owns the message. Running out of memory marks the list
    /// truncated, which the parser reports as out-of-memory.
    pub fn addErrorFmt(
        self: *ErrorList,
        kind: ErrorKind,
        loc: SourceLocation,
        comptime fmt: []const u8,
        args: anytype,
        suggestion: ?[]const u8,
    ) void {
        if (self.panic_mode) return;
        if (self.errors.items.len >= self.max_errors) return;
        if (self.recordedAt(loc.offset)) return;

        const message = self.allocator.print(fmt, args) catch {
            self.errors_truncated = true;
            return;
        };
        self.owned_messages.append(self.allocator, message) catch {
            self.allocator.free(message);
            self.errors_truncated = true;
            return;
        };
        self.errors.append(self.allocator, .{
            .kind = kind,
            .location = loc,
            .message = message,
            .token_text = null,
            .expected = null,
            .suggestion = suggestion,
        }) catch {
            self.errors_truncated = true;
        };
    }

    /// Add an error with token context
    pub fn addErrorAt(
        self: *ErrorList,
        kind: ErrorKind,
        tok: Token,
        message: []const u8,
    ) void {
        if (self.panic_mode) return;
        if (self.errors.items.len >= self.max_errors) return;
        if (self.recordedAt(tok.start)) return;

        const token_text = if (tok.len > 0 and tok.len <= 20)
            tok.text(self.source)
        else
            null;

        self.errors.append(self.allocator, .{
            .kind = kind,
            .location = tok.location(),
            .message = message,
            .token_text = token_text,
            .expected = null,
            .suggestion = defaultSuggestion(kind),
        }) catch {
            self.errors_truncated = true;
        };
    }

    /// Add an "expected X, found Y" error
    pub fn addExpectedError(
        self: *ErrorList,
        tok: Token,
        expected: []const u8,
    ) void {
        if (self.panic_mode) return;
        if (self.errors.items.len >= self.max_errors) return;
        if (self.recordedAt(tok.start)) return;

        const token_text = if (tok.len > 0 and tok.len <= 20)
            tok.text(self.source)
        else
            null;

        self.errors.append(self.allocator, .{
            .kind = .expected_token,
            .location = tok.location(),
            .message = "unexpected token",
            .token_text = token_text,
            .expected = expected,
        }) catch {
            self.errors_truncated = true;
        };
    }

    /// Enter panic mode (suppress further errors until synchronization)
    pub fn enterPanicMode(self: *ErrorList) void {
        self.panic_mode = true;
    }

    /// Exit panic mode (after synchronizing to known good state)
    pub fn exitPanicMode(self: *ErrorList) void {
        self.panic_mode = false;
    }

    /// Check if any errors have been recorded
    pub fn hasErrors(self: *const ErrorList) bool {
        return self.errors.items.len > 0 or self.errors_truncated;
    }

    /// True when an error could not be recorded because the append failed.
    /// The parser reads this to turn an out-of-memory inside error reporting
    /// back into `error.OutOfMemory` rather than a generic parse failure.
    pub fn outOfMemory(self: *const ErrorList) bool {
        return self.errors_truncated;
    }

    /// Get error count
    pub fn errorCount(self: *const ErrorList) usize {
        return self.errors.items.len;
    }

    /// Format a single error to a buffer (for simple output)
    pub fn formatFirstError(self: *const ErrorList, buf: []u8) []const u8 {
        if (self.errors.items.len == 0) return "";

        const err = self.errors.items[0];
        var pos: usize = 0;

        // Simple formatting: "error at line:col: message"
        const prefix = "error at ";
        if (pos + prefix.len < buf.len) {
            @memcpy(buf[pos..][0..prefix.len], prefix);
            pos += prefix.len;
        }

        // Format line number
        var line_buf: [16]u8 = undefined;
        const line_str = std.fmt.bufPrint(&line_buf, "{}:{}: ", .{ err.location.line, err.location.column }) catch return buf[0..pos];
        if (pos + line_str.len < buf.len) {
            @memcpy(buf[pos..][0..line_str.len], line_str);
            pos += line_str.len;
        }

        // Add message
        const msg_len = @min(err.message.len, buf.len - pos);
        if (msg_len > 0) {
            @memcpy(buf[pos..][0..msg_len], err.message[0..msg_len]);
            pos += msg_len;
        }

        return buf[0..pos];
    }

    /// Get errors as slice
    pub fn getErrors(self: *const ErrorList) []const ParseError {
        return self.errors.items;
    }
};

// --- Tests ---

test "error formatting" {
    const source = "let x = ;\nlet y = 2;";
    var list = ErrorList.init(std.testing.allocator, source);
    defer list.deinit();

    list.addError(.expected_expression, .{ .line = 1, .column = 9, .offset = 8 }, "expected expression");

    try std.testing.expect(list.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), list.errorCount());

    var buf: [1024]u8 = undefined;
    const output = list.formatFirstError(&buf);
    try std.testing.expect(output.len > 0);
    // The format is "error at line:column: message" over the error added above.
    try std.testing.expectEqualStrings("error at 1:9: expected expression", output);
}

test "panic mode suppresses errors" {
    const source = "x y z";
    var list = ErrorList.init(std.testing.allocator, source);
    defer list.deinit();

    list.addError(.unexpected_token, .{ .line = 1, .column = 1, .offset = 0 }, "error 1");
    list.enterPanicMode();
    list.addError(.unexpected_token, .{ .line = 1, .column = 3, .offset = 2 }, "error 2");
    list.addError(.unexpected_token, .{ .line = 1, .column = 5, .offset = 4 }, "error 3");
    list.exitPanicMode();
    list.addError(.unexpected_token, .{ .line = 1, .column = 7, .offset = 6 }, "error 4");

    // Only first and last should be recorded
    try std.testing.expectEqual(@as(usize, 2), list.errorCount());
}

test "max errors limit" {
    const source = "test";
    var list = ErrorList.init(std.testing.allocator, source);
    defer list.deinit();
    list.max_errors = 3;

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        list.addError(.unexpected_token, .{ .line = 1, .column = 1, .offset = @intCast(i) }, "error");
    }

    try std.testing.expectEqual(@as(usize, 3), list.errorCount());
}
