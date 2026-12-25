//! zttp:sql - registered SQL queries backed by SQLite.
//!
//! Exports:
//!   sql(name, statement) -> boolean
//!     Registers a named query. Redundant with an identical statement is
//!     idempotent; a different statement for the same name throws.
//!   sqlOne(name, params?) -> object | undefined
//!     Executes a SELECT and returns the first row (or undefined).
//!   sqlMany(name, params?) -> object[]
//!     Executes a SELECT and returns all rows.
//!   sqlExec(name, params?) -> { rowsAffected, lastInsertRowId? }
//!     Executes a write statement.

const std = @import("std");
const sdk = @import("zttp-sdk");
const util = @import("../internal/util.zig");

pub const MODULE_STATE_SLOT: usize = 2; // module_slots.Slot.sql

pub const binding = sdk.ModuleBinding{
    .specifier = "zttp:sql",
    .name = "sql",
    .summary = "Register every statement once with sql(name, statement) at module scope, " ++
        "then execute it by that name: the first argument of sqlOne, sqlMany, and sqlExec " ++
        "is the registered name, never SQL text. Bind values as named parameters like :id.",
    .required_capabilities = &.{ .sqlite, .policy_check },
    .stateful = true,
    .contract_section = "sql",
    .sandboxable = true,
    .exports = &.{
        .{
            .name = "sql",
            // Registration only: registerQuery stores an owned name/statement
            // pair in a map. ensureDb is lazy and belongs to the query
            // executors below, so declaring a statement opens no database.
            .required_capabilities = &.{},
            .module_func = sqlRegisterImpl,
            .arg_count = 2,
            .effect = .write,
            .before_authentication = true,
            .returns = .boolean,
            .param_types = &.{ .string, .string },
            .param_names = &.{ "name", "statement" },
            .traceable = false,
            .contract_extractions = &.{.{ .category = .sql_registration }},
        },
        .{
            .name = "sqlOne",
            .module_func = sqlOneImpl,
            .arg_count = 2,
            .effect = .read,
            .returns = .optional_object,
            // sqlOne(name, params?): the params object is optional (impl uses it
            // only when args.len >= 2), so `sqlOne("listTodos")` is valid. Without
            // required_arg_count the arity rule defaulted to param_count (2) and
            // rejected the shipped one-arg form with ZTS202.
            .param_types = &.{ .string, .object },
            .param_names = &.{ "name", "params" },
            .required_arg_count = 1,
            .failure_severity = .expected,
            // An unknowable-provenance read: the value came from persistent
            // cross-call state and this call holds no reference to what wrote it.
            // `.unknown` is the claim of ignorance, which the sink handles by
            // clearing every property it decides instead of holding it. The
            // declared label below stays: it still says what kind of store this
            // is. `derives_from_args` would be a no-op here - `argDerivedLabels`
            // unions only this call's own arguments, never what a separate write
            // put in the store.
            .return_labels = .{ .internal = true, .unknown = true },
        },
        .{
            .name = "sqlMany",
            .module_func = sqlManyImpl,
            .arg_count = 2,
            .effect = .read,
            .returns = .object,
            // `.object` for a value that is an ARRAY of rows. The kind
            // vocabulary has no array member, so the shape is spelled here -
            // and the imprecision was not cosmetic: a recorded draft read `.ok`
            // and `.value` off this result, which the checker proved safe and
            // the runtime faulted on with error.TypeError.
            .signature = .{ .params = &.{ "string", "object" }, .returns = "object[]" },
            .param_types = &.{ .string, .object },
            .param_names = &.{ "name", "params" },
            .required_arg_count = 1,
            // An unknowable-provenance read: the value came from persistent
            // cross-call state and this call holds no reference to what wrote it.
            // `.unknown` is the claim of ignorance, which the sink handles by
            // clearing every property it decides instead of holding it. The
            // declared label below stays: it still says what kind of store this
            // is. `derives_from_args` would be a no-op here - `argDerivedLabels`
            // unions only this call's own arguments, never what a separate write
            // put in the store.
            .return_labels = .{ .internal = true, .unknown = true },
        },
        .{
            .name = "sqlExec",
            .module_func = sqlExecImpl,
            .arg_count = 2,
            .effect = .write,
            .returns = .object,
            // The shape this module's own header states.
            .signature = .{
                .params = &.{ "string", "object" },
                .returns = "{ rowsAffected: number; lastInsertRowId?: number }",
            },
            .param_types = &.{ .string, .object },
            .param_names = &.{ "name", "params" },
            .required_arg_count = 1,
            // `rowsAffected` and `lastInsertRowId` come from the database, so
            // a statement that selects or filters on stored rows reports a
            // count of values a separate `sqlExec` wrote. Same `.unknown`
            // claim as `sqlOne`.
            .return_labels = .{ .internal = true, .unknown = true },
        },
    },
};

pub const SqlStore = struct {
    allocator: std.mem.Allocator,
    db_path: ?[]const u8 = null,
    db: ?*sdk.SqliteDb = null,
    queries: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator, db_path: ?[]const u8) !SqlStore {
        return .{
            .allocator = allocator,
            .db_path = if (db_path) |path| try allocator.dupe(u8, path) else null,
            .db = null,
            .queries = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn configure(self: *SqlStore, db_path: ?[]const u8) !void {
        const new_path = if (db_path) |path| try self.allocator.dupe(u8, path) else null;

        if (self.db) |db| {
            sdk.sqliteClose(db);
            self.db = null;
        }
        if (self.db_path) |existing| self.allocator.free(existing);
        self.db_path = new_path;
    }

    fn deinitSelf(self: *SqlStore) void {
        if (self.db) |db| sdk.sqliteClose(db);
        if (self.db_path) |path| self.allocator.free(path);

        var it = self.queries.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.queries.deinit();
    }

    pub fn sdkDeinit(ptr: *anyopaque) callconv(.c) void {
        const self: *SqlStore = @ptrCast(@alignCast(ptr));
        const allocator = self.allocator;
        self.deinitSelf();
        allocator.destroy(self);
    }

    fn registerQuery(self: *SqlStore, name: []const u8, statement: []const u8) !void {
        if (self.queries.get(name)) |existing| {
            if (std.mem.eql(u8, existing, statement)) return;
            return error.DuplicateQueryName;
        }
        const name_owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_owned);
        const stmt_owned = try self.allocator.dupe(u8, statement);
        errdefer self.allocator.free(stmt_owned);
        try self.queries.put(name_owned, stmt_owned);
    }

    fn getQuery(self: *SqlStore, name: []const u8) ?[]const u8 {
        return self.queries.get(name);
    }

    fn ensureDb(self: *SqlStore, handle: *sdk.ModuleHandle) !*sdk.SqliteDb {
        if (self.db) |db| return db;
        const path = self.db_path orelse return error.MissingDatabasePath;
        const db = try sdk.sqliteOpen(handle, path);
        self.db = db;
        return db;
    }
};

test "SqlStore configure preserves its path after allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();

    const store = try allocator.create(SqlStore);
    store.* = try SqlStore.init(allocator, "existing.sqlite");
    defer SqlStore.sdkDeinit(@ptrCast(store));

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, store.configure("replacement.sqlite"));
    try std.testing.expectEqualStrings("existing.sqlite", store.db_path.?);

    failing.fail_index = std.math.maxInt(usize);
    try store.configure("replacement.sqlite");
    try std.testing.expectEqualStrings("replacement.sqlite", store.db_path.?);
}

fn getOrCreateStore(handle: *sdk.ModuleHandle) !*SqlStore {
    if (sdk.getModuleState(handle, SqlStore, MODULE_STATE_SLOT)) |store| return store;
    const allocator = sdk.getStateAllocator(handle);
    const store = try allocator.create(SqlStore);
    errdefer allocator.destroy(store);
    store.* = try SqlStore.init(allocator, null);
    errdefer store.deinitSelf();
    try sdk.setModuleState(handle, MODULE_STATE_SLOT, @ptrCast(store), SqlStore.sdkDeinit);
    return store;
}

fn sqlRegisterImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    if (args.len < 2) return util.throwTypeError(handle, "sql() expects a query name and SQL statement");

    const name = sdk.extractString(args[0]) orelse return util.throwTypeError(handle, "sql() query name must be a string");
    const statement = sdk.extractString(args[1]) orelse return util.throwTypeError(handle, "sql() SQL statement must be a string");

    const store = getOrCreateStore(handle) catch return sdk.throwError(handle, "Error", "failed to initialize sql store");
    store.registerQuery(name, statement) catch |err| {
        return switch (err) {
            error.DuplicateQueryName => sdk.throwError(handle, "Error", "sql() query name already registered with a different statement"),
            else => sdk.throwError(handle, "Error", "failed to register sql query"),
        };
    };

    return sdk.JSValue.true_val;
}

fn sqlOneImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    return executeQuery(handle, args, .one);
}

fn sqlManyImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    return executeQuery(handle, args, .many);
}

fn sqlExecImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    return executeQuery(handle, args, .exec);
}

const ExecMode = enum { one, many, exec };

fn executeQuery(handle: *sdk.ModuleHandle, args: []const sdk.JSValue, mode: ExecMode) anyerror!sdk.JSValue {
    if (args.len == 0) return util.throwTypeError(handle, "sql query name must be provided");

    const name = sdk.extractString(args[0]) orelse return util.throwTypeError(handle, "sql query name must be a string");
    const allowed = switch (mode) {
        .one, .many => sdk.allowsSqlQuery(handle, name),
        .exec => sdk.allowsSqlWrite(handle, name),
    };
    if (!allowed) return util.throwCapabilityPolicyError(handle, "sql query", name);

    const store = getOrCreateStore(handle) catch return sdk.throwError(handle, "Error", "failed to initialize sql store");
    const statement = store.getQuery(name) orelse return sdk.throwError(handle, "Error", "SQL query not registered");
    const db = store.ensureDb(handle) catch |err| {
        return switch (err) {
            error.MissingDatabasePath => sdk.throwError(handle, "Error", "SQL query execution requires --sqlite <FILE>"),
            else => sdk.throwError(handle, "Error", "failed to open sqlite database"),
        };
    };

    const stmt = sdk.sqlitePrepare(db, statement) orelse return sdk.throwError(handle, "SqlError", sdk.sqliteErrmsg(db));
    defer sdk.sqliteFinalize(stmt);

    const readonly = sdk.sqliteReadonly(stmt);
    switch (mode) {
        .one, .many => if (!readonly) return sdk.throwError(handle, "Error", "sqlOne/sqlMany require a read-only SELECT statement"),
        .exec => if (readonly) return sdk.throwError(handle, "Error", "sqlExec requires a write statement"),
    }

    const params_val: sdk.JSValue = if (args.len >= 2) args[1] else sdk.JSValue.undefined_val;
    bindParams(handle, stmt, params_val) catch |err| {
        return switch (err) {
            error.ExpectedParamsObject => util.throwTypeError(handle, "SQL params must be an object"),
            error.UnsupportedParamType => util.throwTypeError(handle, "SQL params only support string, number, boolean, or undefined"),
            error.MissingParameter => sdk.throwError(handle, "SqlError", "missing SQL parameter"),
            error.ExtraParameter => sdk.throwError(handle, "SqlError", "unexpected SQL parameter"),
            error.PositionalParametersUnsupported => sdk.throwError(handle, "SqlError", "SQL statements must use named parameters"),
            else => sdk.throwError(handle, "SqlError", sdk.sqliteStmtErrmsg(stmt)),
        };
    };

    return (switch (mode) {
        .one => executeOne(handle, stmt),
        .many => executeMany(handle, stmt),
        .exec => executeExec(handle, db, stmt, statement),
    }) catch |err| switch (err) {
        error.UnsupportedBlobColumn => sdk.throwError(handle, "SqlError", "BLOB columns are not supported"),
        error.IntegerPrecisionLoss => sdk.throwError(handle, "SqlError", "INTEGER value exceeds the safe range for a JS number (+/-2^53)"),
        else => err,
    };
}

fn executeOne(handle: *sdk.ModuleHandle, stmt: *sdk.SqliteStmt) !sdk.JSValue {
    const rc = sdk.sqliteStep(stmt);
    if (rc == sdk.sqlite_done) return sdk.JSValue.undefined_val;
    if (rc != sdk.sqlite_row) return sdk.throwError(handle, "SqlError", sdk.sqliteStmtErrmsg(stmt));
    return buildRowObject(handle, stmt);
}

const row_cap_message = std.fmt.comptimePrint("sqlMany returned more than {d} rows; add a LIMIT or page the query", .{sdk.max_array_len});

fn executeMany(handle: *sdk.ModuleHandle, stmt: *sdk.SqliteStmt) !sdk.JSValue {
    const result = try sdk.createArray(handle);
    var count: u32 = 0;
    while (true) {
        const rc = sdk.sqliteStep(stmt);
        if (rc == sdk.sqlite_done) break;
        if (rc != sdk.sqlite_row) return sdk.throwError(handle, "SqlError", sdk.sqliteStmtErrmsg(stmt));
        if (count >= sdk.max_array_len) return sdk.throwError(handle, "SqlError", row_cap_message);
        const row = try buildRowObject(handle, stmt);
        try sdk.arrayPush(handle, result, row);
        count += 1;
    }
    return result;
}

fn executeExec(handle: *sdk.ModuleHandle, db: *sdk.SqliteDb, stmt: *sdk.SqliteStmt, statement: []const u8) !sdk.JSValue {
    const rc = sdk.sqliteStep(stmt);
    if (rc != sdk.sqlite_done) return sdk.throwError(handle, "SqlError", sdk.sqliteStmtErrmsg(stmt));

    const result = try sdk.createObject(handle);
    const changes = sdk.sqliteChanges(db);
    try sdk.objectSet(handle, result, "rowsAffected", sdk.JSValue.fromInt(changes));

    // Only surface lastInsertRowId when an INSERT/REPLACE statement actually
    // inserted at least one row. sqlite3_last_insert_rowid() is sticky on the
    // connection across UPDATE/DELETE statements and pooled requests, so
    // reading it unconditionally leaks a prior INSERT's rowid.
    if (changes > 0 and isInsertStatement(statement)) {
        const insert_id = sdk.sqliteLastInsertRowId(db);
        try sdk.objectSet(handle, result, "lastInsertRowId", try int64ToJsNumber(insert_id));
    }
    return result;
}

fn skipSqlTrivia(sql: []const u8, start: usize) usize {
    var i = start;
    while (i < sql.len) {
        if (std.ascii.isWhitespace(sql[i])) {
            i += 1;
            continue;
        }
        if (sql[i] == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            i += 2;
            while (i < sql.len and sql[i] != '\n') : (i += 1) {}
            continue;
        }
        if (sql[i] == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            i += 2;
            while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < sql.len) {
                i += 2;
            } else {
                i = sql.len;
            }
            continue;
        }
        break;
    }
    return i;
}

fn readSqlWord(sql: []const u8, start: usize) struct { word: []const u8, next: usize } {
    var i = start;
    while (i < sql.len and (std.ascii.isAlphanumeric(sql[i]) or sql[i] == '_')) : (i += 1) {}
    return .{ .word = sql[start..i], .next = i };
}

fn skipSqlQuoted(sql: []const u8, start: usize, quote: u8) ?usize {
    var i = start + 1;
    while (i < sql.len) {
        if (sql[i] == quote) {
            if (i + 1 < sql.len and sql[i + 1] == quote) {
                i += 2;
                continue;
            }
            return i + 1;
        }
        i += 1;
    }
    return null;
}

fn skipSqlIdentifier(sql: []const u8, start: usize) ?usize {
    if (start >= sql.len) return null;
    switch (sql[start]) {
        '"', '`' => return skipSqlQuoted(sql, start, sql[start]),
        '[' => {
            const close = std.mem.findScalarPos(u8, sql, start + 1, ']') orelse return null;
            return close + 1;
        },
        else => {
            const tok = readSqlWord(sql, start);
            if (tok.word.len == 0) return null;
            return tok.next;
        },
    }
}

fn skipBalancedParens(sql: []const u8, start: usize) ?usize {
    if (start >= sql.len or sql[start] != '(') return null;
    var depth: usize = 1;
    var i = start + 1;
    while (i < sql.len and depth > 0) {
        const c = sql[i];
        if (c == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            i += 2;
            while (i < sql.len and sql[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            i += 2;
            while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < sql.len) {
                i += 2;
            } else {
                return null;
            }
            continue;
        }
        if (c == '\'' or c == '"' or c == '`') {
            i = skipSqlQuoted(sql, i, c) orelse return null;
            continue;
        }
        if (c == '[') {
            const close = std.mem.findScalarPos(u8, sql, i + 1, ']') orelse return null;
            i = close + 1;
            continue;
        }
        if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
        }
        i += 1;
    }
    return if (depth == 0) i else null;
}

/// True when `sql` is an `INSERT` or `REPLACE` statement, including when
/// preceded by whitespace, SQL comments, or a `WITH [RECURSIVE] ...` CTE clause.
fn isInsertStatement(sql: []const u8) bool {
    var pos = skipSqlTrivia(sql, 0);
    const first = readSqlWord(sql, pos);
    if (first.word.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(first.word, "INSERT") or
        std.ascii.eqlIgnoreCase(first.word, "REPLACE")) return true;
    if (!std.ascii.eqlIgnoreCase(first.word, "WITH")) return false;

    pos = skipSqlTrivia(sql, first.next);
    const maybe_recursive = readSqlWord(sql, pos);
    if (std.ascii.eqlIgnoreCase(maybe_recursive.word, "RECURSIVE")) {
        const after_rec = skipSqlTrivia(sql, maybe_recursive.next);
        const peek = readSqlWord(sql, after_rec);
        if (after_rec < sql.len and sql[after_rec] != '(' and !std.ascii.eqlIgnoreCase(peek.word, "AS")) {
            pos = after_rec;
        }
    }

    while (true) {
        pos = skipSqlIdentifier(sql, pos) orelse return false;
        pos = skipSqlTrivia(sql, pos);

        // Optional CTE column list: (col1, col2, ...)
        if (pos < sql.len and sql[pos] == '(') {
            pos = skipBalancedParens(sql, pos) orelse return false;
            pos = skipSqlTrivia(sql, pos);
        }

        const as_tok = readSqlWord(sql, pos);
        if (!std.ascii.eqlIgnoreCase(as_tok.word, "AS")) return false;
        pos = skipSqlTrivia(sql, as_tok.next);

        // Optional [NOT] MATERIALIZED modifier
        const mod1 = readSqlWord(sql, pos);
        if (std.ascii.eqlIgnoreCase(mod1.word, "NOT")) {
            pos = skipSqlTrivia(sql, mod1.next);
            const mod2 = readSqlWord(sql, pos);
            if (!std.ascii.eqlIgnoreCase(mod2.word, "MATERIALIZED")) return false;
            pos = skipSqlTrivia(sql, mod2.next);
        } else if (std.ascii.eqlIgnoreCase(mod1.word, "MATERIALIZED")) {
            pos = skipSqlTrivia(sql, mod1.next);
        }

        pos = skipBalancedParens(sql, pos) orelse return false;
        pos = skipSqlTrivia(sql, pos);

        if (pos < sql.len and sql[pos] == ',') {
            pos = skipSqlTrivia(sql, pos + 1);
            continue;
        }
        break;
    }

    const main_verb = readSqlWord(sql, pos);
    return std.ascii.eqlIgnoreCase(main_verb.word, "INSERT") or
        std.ascii.eqlIgnoreCase(main_verb.word, "REPLACE");
}

fn bindParams(handle: *sdk.ModuleHandle, stmt: *sdk.SqliteStmt, params_val: sdk.JSValue) !void {
    const param_count = sdk.sqliteParamCount(stmt);
    if (param_count == 0) {
        if (!params_val.isUndefined()) {
            if (!sdk.isObject(params_val)) return error.ExpectedParamsObject;
            const keys = try sdk.objectKeys(handle, params_val);
            const keys_len = sdk.arrayLength(keys) orelse 0;
            if (keys_len > 0) return error.ExtraParameter;
        }
        return;
    }

    if (params_val.isUndefined()) return error.MissingParameter;
    if (!sdk.isObject(params_val)) return error.ExpectedParamsObject;

    const keys = try sdk.objectKeys(handle, params_val);
    const keys_len = sdk.arrayLength(keys) orelse 0;

    var used = std.ArrayList(bool).empty;
    defer used.deinit(sdk.getAllocator(handle));
    try used.appendNTimes(sdk.getAllocator(handle), false, keys_len);

    var idx: u32 = 1;
    while (idx <= param_count) : (idx += 1) {
        const param_name = sdk.sqliteParamName(stmt, idx) orelse return error.PositionalParametersUnsupported;
        var matched = false;
        var k: u32 = 0;
        while (k < keys_len) : (k += 1) {
            const key_val = sdk.arrayGet(handle, keys, k) orelse continue;
            const key_str = sdk.extractString(key_val) orelse continue;
            if (!std.mem.eql(u8, key_str, param_name)) continue;
            const provided = sdk.objectGet(handle, params_val, key_str) orelse sdk.JSValue.undefined_val;
            try bindValue(stmt, idx, provided);
            used.items[k] = true;
            matched = true;
            break;
        }
        if (!matched) return error.MissingParameter;
    }

    for (used.items) |u| {
        if (!u) return error.ExtraParameter;
    }
}

fn bindValue(stmt: *sdk.SqliteStmt, index: u32, v: sdk.JSValue) !void {
    if (v.isUndefined() or v.isNull()) return sdk.sqliteBindNull(stmt, index);
    if (v.isTrue()) return sdk.sqliteBindInt64(stmt, index, 1);
    if (v.isFalse()) return sdk.sqliteBindInt64(stmt, index, 0);
    if (v.toInt()) |i| return sdk.sqliteBindInt64(stmt, index, i);
    if (v.toFloat()) |f| {
        // A whole-number JS value outside +/-2^31 is stored as a raw double and
        // misses toInt(). Bind it as INTEGER (not REAL) when it is a finite,
        // fractional-free value inside i64 range so integer comparisons and the
        // read-back column type behave as expected.
        // Upper bound is strict against exactly 2^63: maxInt(i64) (2^63-1) is not
        // f64-representable and @floatFromInt rounds it UP to 2^63, so an
        // inclusive `<=` would admit f == 2^63, and @intFromFloat(2^63) is out of
        // i64 range (panic in safe builds, UB in ReleaseFast). The lower bound is
        // exact (minInt(i64) == -2^63 is f64-representable) and stays inclusive.
        if (std.math.isFinite(f) and @floor(f) == f and
            f >= @as(f64, @floatFromInt(std.math.minInt(i64))) and
            f < 9223372036854775808.0)
        {
            return sdk.sqliteBindInt64(stmt, index, @intFromFloat(f));
        }
        return sdk.sqliteBindDouble(stmt, index, f);
    }
    if (sdk.extractString(v)) |s| return sdk.sqliteBindText(stmt, index, s);
    return error.UnsupportedParamType;
}

fn buildRowObject(handle: *sdk.ModuleHandle, stmt: *sdk.SqliteStmt) !sdk.JSValue {
    const row = try sdk.createObject(handle);
    const column_count = sdk.sqliteColumnCount(stmt);
    var i: u32 = 0;
    while (i < column_count) : (i += 1) {
        const cell = try buildColumnValue(handle, stmt, i);
        try sdk.objectSet(handle, row, sdk.sqliteColumnName(stmt, i), cell);
    }
    return row;
}

/// Maximum i64 value representable exactly as an f64 (2^53). Beyond this,
/// @floatFromInt would round silently, corrupting the value seen by JS.
const F64_SAFE_INTEGER: i64 = 9007199254740992;

/// Convert a SQLite i64 to a JS number, surfacing an explicit error when the
/// value cannot be represented exactly as an f64 rather than returning a
/// silently-rounded result.
fn int64ToJsNumber(v: i64) !sdk.JSValue {
    if (v > F64_SAFE_INTEGER or v < -F64_SAFE_INTEGER) return error.IntegerPrecisionLoss;
    return sdk.numberFromF64(@floatFromInt(v));
}

fn buildColumnValue(handle: *sdk.ModuleHandle, stmt: *sdk.SqliteStmt, index: u32) !sdk.JSValue {
    return switch (sdk.sqliteColumnType(stmt, index)) {
        sdk.sqlite_integer => try int64ToJsNumber(sdk.sqliteColumnInt64(stmt, index)),
        sdk.sqlite_float => sdk.JSValue.fromFloat(sdk.sqliteColumnDouble(stmt, index)),
        sdk.sqlite_text => try sdk.createString(handle, sdk.sqliteColumnText(stmt, index)),
        sdk.sqlite_null => sdk.JSValue.undefined_val,
        sdk.sqlite_blob => error.UnsupportedBlobColumn,
        else => sdk.JSValue.undefined_val,
    };
}

test "bindParams rejects non-object params even when statement has zero parameters" {
    const fake_handle: *sdk.ModuleHandle = @ptrFromInt(8);
    const fake_stmt: *sdk.SqliteStmt = @ptrFromInt(8);

    try bindParams(fake_handle, fake_stmt, sdk.JSValue.undefined_val);
    try std.testing.expectError(
        error.ExpectedParamsObject,
        bindParams(fake_handle, fake_stmt, sdk.JSValue.fromInt(42)),
    );
}

test "isInsertStatement classifies direct, commented, and CTE SQL statements" {
    try std.testing.expect(!isInsertStatement(""));
    try std.testing.expect(!isInsertStatement("SELECT * FROM users"));
    try std.testing.expect(!isInsertStatement("UPDATE users SET name = 'a' WHERE id = 1"));
    try std.testing.expect(!isInsertStatement("DELETE FROM users WHERE id = 1"));
    try std.testing.expect(!isInsertStatement("CREATE TABLE t (id INTEGER)"));
    try std.testing.expect(!isInsertStatement("-- only a comment"));
    try std.testing.expect(!isInsertStatement("/* unterminated comment INSERT INTO t VALUES (1)"));

    try std.testing.expect(isInsertStatement("INSERT INTO users (name) VALUES ('a')"));
    try std.testing.expect(isInsertStatement("  \t\r\ninsert into users (name) values ('a')"));
    try std.testing.expect(isInsertStatement("REPLACE INTO users (id, name) VALUES (1, 'a')"));
    try std.testing.expect(isInsertStatement("-- leading line comment\nINSERT INTO users VALUES (1)"));
    try std.testing.expect(isInsertStatement("/* block comment */ -- line comment\n INSERT INTO users VALUES (1)"));

    try std.testing.expect(isInsertStatement("WITH cte AS (SELECT 1 AS x) INSERT INTO t SELECT x FROM cte"));
    try std.testing.expect(isInsertStatement("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM cnt WHERE x < 3) INSERT INTO t SELECT x FROM cnt"));
    try std.testing.expect(isInsertStatement("WITH a AS NOT MATERIALIZED (SELECT 1), b(y) AS MATERIALIZED (SELECT 2) REPLACE INTO t SELECT * FROM b"));

    try std.testing.expect(!isInsertStatement("WITH cte AS (SELECT 1 AS x) UPDATE t SET v = (SELECT x FROM cte)"));
    try std.testing.expect(!isInsertStatement("WITH cte AS (SELECT 'INSERT' AS x /* ) */) UPDATE t SET v = 1"));
    try std.testing.expect(!isInsertStatement("WITH \"insert\" AS (SELECT 1) UPDATE t SET v = 1"));
    try std.testing.expect(!isInsertStatement("WITH cte AS (SELECT 1) DELETE FROM t WHERE id IN (SELECT * FROM cte)"));
    try std.testing.expect(!isInsertStatement("WITH cte AS (SELECT 1) SELECT * FROM cte"));
}
