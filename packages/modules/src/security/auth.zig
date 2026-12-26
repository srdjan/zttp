//! zttp:auth - Authentication and JWT utilities
//!
//! Exports:
//!   parseBearer(header) -> string | undefined
//!   jwtVerify(token, secret, options?) -> Result<claims, string>
//!   jwtSign(claims_json, secret) -> string | undefined
//!   verifyWebhookSignature(payload, secret, signature) -> boolean
//!   timingSafeEqual(a, b) -> boolean

const std = @import("std");
const sdk = @import("zttp-sdk");

const base64url = std.base64.url_safe_no_pad;
const MAC_LEN = 32;

pub const binding = sdk.ModuleBinding{
    .specifier = "zttp:auth",
    .name = "auth",
    .required_capabilities = &.{ .crypto, .clock },
    .exports = &.{
        .{
            .name = "parseBearer",
            .derives_from_args = true,
            // Splits a header string. Reaches neither crypto nor the clock.
            .required_capabilities = &.{},
            .module_func = parseBearerImpl,
            .arg_count = 1,
            .effect = .none,
            .returns = .optional_string,
            .param_types = &.{.string},
            .param_names = &.{"authorizationHeader"},
            .failure_severity = .expected,
            .contract_flags = .{ .sets_bearer_auth = true },
            .return_labels = .{ .credential = true },
            .laws = &.{.pure},
        },
        .{
            .name = "jwtVerify",
            // hmacSha256 for the signature, nowMs for the exp claim.
            .required_capabilities = &.{ .crypto, .clock },
            .module_func = jwtVerifyImpl,
            .arg_count = 3,
            .required_arg_count = 2,
            .effect = .read,
            .returns = .result,
            // (token, secret, alg?) - the optional third algorithm argument is
            // documented (`jwtVerify(token, secret, "HS256")`), but callers may
            // omit it and use the verifier's HS256 default.
            .param_types = &.{ .string, .string, .string },
            .param_names = &.{ "token", "secret", "algorithm" },
            .failure_severity = .critical,
            .contract_flags = .{ .sets_jwt_auth = true },
            .verifies = .{ .key_arg = 1, .credential_arg = 0 },
            .return_labels = .{ .credential = true, .validated = true },
            .laws = &.{
                .{ .absorbing = .{
                    .arg_position = 0,
                    .argument_shape = .empty_string_literal,
                    .residue = .result_err,
                } },
            },
        },
        // hmacSha256 only: the caller supplies every claim, including exp.
        .{ .name = "jwtSign", .derives_from_args = true, .required_capabilities = &.{.crypto}, .module_func = jwtSignImpl, .arg_count = 2, .effect = .none, .returns = .string, .param_types = &.{ .string, .string }, .param_names = &.{ "claimsJson", "secret" }, .return_labels = .{ .credential = true } },
        .{
            .name = "verifyWebhookSignature",
            // hmacSha256 over the payload; no time window is checked here.
            .required_capabilities = &.{.crypto},
            .module_func = verifyWebhookSignatureImpl,
            .arg_count = 3,
            .effect = .none,
            .returns = .boolean,
            .param_types = &.{ .string, .string, .string },
            .param_names = &.{ "payload", "secret", "signature" },
            .verifies = .{ .key_arg = 1, .credential_arg = 2, .payload_arg = 0 },
            // false means a bad signature or a length mismatch: an authentication
            // failure the handler must answer.
            .failure_severity = .critical,
            .laws = &.{.pure},
        },
        .{
            .name = "timingSafeEqual",
            // A constant-time byte compare. No crypto primitive, no clock.
            .required_capabilities = &.{},
            .module_func = timingSafeEqualImpl,
            .arg_count = 2,
            .effect = .none,
            .returns = .boolean,
            .param_types = &.{ .string, .string },
            .param_names = &.{ "a", "b" },
            .laws = &.{.pure},
        },
    },
};

fn parseBearerImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    const header = (sdk.decodeArgs(&.{.string}, args) orelse return sdk.JSValue.undefined_val)[0];

    if (header.len < 7 or !std.ascii.eqlIgnoreCase(header[0..7], "Bearer ")) return sdk.JSValue.undefined_val;
    const token = header[7..];
    if (token.len == 0) return sdk.JSValue.undefined_val;
    return sdk.createString(handle, token) catch sdk.JSValue.undefined_val;
}

fn jwtVerifyImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    if (args.len < 2) return sdk.resultErr(handle, "missing arguments");
    const token_str = sdk.extractString(args[0]) orelse return sdk.resultErr(handle, "token must be a string");
    const secret = sdk.extractString(args[1]) orelse return sdk.resultErr(handle, "secret must be a string");
    if (secret.len == 0) return sdk.resultErr(handle, "empty secret");
    if (args.len >= 3) {
        const alg = sdk.extractString(args[2]) orelse return sdk.resultErr(handle, "unsupported alg");
        validateCallerAlgorithm(alg) catch return sdk.resultErr(handle, "unsupported alg");
    }

    const parts = splitToken(token_str) orelse return sdk.resultErr(handle, "invalid token format");

    const allocator = sdk.getAllocator(handle);

    // Reject tokens whose header does not advertise the algorithm we verify
    // against. Without this check the HMAC would still match a forged token
    // that supplied a different `alg` (e.g. "none", "HS512", or omitted),
    // because downstream code never reads the header. Per RFC 7519 §5.1 and
    // RFC 8725 §3, the verifier MUST reject any algorithm it did not expect.
    validateHs256Header(allocator, parts.header_b64) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.HeaderTooLong => sdk.resultErr(handle, "jwt header too long"),
        error.InvalidBase64 => sdk.resultErr(handle, "invalid header encoding"),
        error.InvalidJson => sdk.resultErr(handle, "invalid header JSON"),
        error.MissingAlg => sdk.resultErr(handle, "missing alg header"),
        error.UnsupportedAlg => sdk.resultErr(handle, "unsupported alg"),
    };

    var expected_mac: sdk.HmacSha256Mac = undefined;
    try sdk.hmacSha256(handle, parts.signing_input, secret, &expected_mac);

    checkHs256Signature(parts.signature_b64, &expected_mac) catch |err| return sdk.resultErr(handle, switch (err) {
        error.InvalidEncoding => "invalid signature encoding",
        error.InvalidLength => "invalid signature length",
        error.Mismatch => "invalid signature",
    });

    const payload_bytes = decodeBase64url(allocator, parts.payload_b64) catch
        return sdk.resultErr(handle, "invalid payload encoding");
    defer allocator.free(payload_bytes);

    const claims_val = sdk.parseJson(handle, payload_bytes) catch
        return sdk.resultErr(handle, "invalid claims JSON");
    if (!sdk.isObject(claims_val) or sdk.isArray(claims_val)) {
        return sdk.resultErr(handle, "invalid claims JSON");
    }

    const now = @divTrunc(sdk.nowMs(handle) catch return sdk.resultErr(handle, "clock error"), 1000);

    // A present-but-non-numeric (or non-finite) exp/nbf must be rejected, not
    // silently treated as unconstrained: otherwise `{"exp":"9"}` bypasses
    // expiry. Only a wholly-absent claim skips the check.
    if (sdk.objectGet(handle, claims_val, "exp")) |exp_val| {
        const exp_f = sdk.extractFloat(exp_val) orelse return sdk.resultErr(handle, "invalid exp claim");
        checkExp(now, exp_f) catch |err| return sdk.resultErr(handle, switch (err) {
            error.InvalidTimeClaim => "invalid exp claim",
            error.Expired => "token expired",
        });
    }
    if (sdk.objectGet(handle, claims_val, "nbf")) |nbf_val| {
        const nbf_f = sdk.extractFloat(nbf_val) orelse return sdk.resultErr(handle, "invalid nbf claim");
        checkNbf(now, nbf_f) catch |err| return sdk.resultErr(handle, switch (err) {
            error.InvalidTimeClaim => "invalid nbf claim",
            error.NotYetValid => "token not yet valid",
        });
    }

    return sdk.resultOk(handle, claims_val);
}

// ---------------------------------------------------------------------------
// The pieces of `jwtVerify`: the token split, the header check, the signature
// check, and the time checks.
// ---------------------------------------------------------------------------

/// The dot-separated segments of a compact JWS, plus the signing input
/// (`header.payload`) the MAC covers. The signature segment is everything
/// after the second dot, so a further dot fails the signature check.
pub const TokenParts = struct {
    header_b64: []const u8,
    payload_b64: []const u8,
    signature_b64: []const u8,
    signing_input: []const u8,
};

pub fn splitToken(token: []const u8) ?TokenParts {
    const first_dot = std.mem.findScalar(u8, token, '.') orelse return null;
    const rest = token[first_dot + 1 ..];
    const second_dot = std.mem.findScalar(u8, rest, '.') orelse return null;
    return .{
        .header_b64 = token[0..first_dot],
        .payload_b64 = rest[0..second_dot],
        .signature_b64 = rest[second_dot + 1 ..],
        .signing_input = token[0 .. first_dot + 1 + second_dot],
    };
}

pub const SignatureError = error{ InvalidEncoding, InvalidLength, Mismatch };

/// Decode the base64url signature segment and compare it in constant time
/// with the MAC the caller computed over the signing input.
pub fn checkHs256Signature(signature_b64: []const u8, expected_mac: *const [MAC_LEN]u8) SignatureError!void {
    if (std.mem.findScalar(u8, signature_b64, '=') != null) return error.InvalidEncoding;
    const sig_decoded_len = base64url.Decoder.calcSizeForSlice(signature_b64) catch return error.InvalidEncoding;
    if (sig_decoded_len != MAC_LEN) return error.InvalidLength;

    var sig_decoded: [MAC_LEN]u8 = undefined;
    base64url.Decoder.decode(&sig_decoded, signature_b64) catch return error.InvalidEncoding;

    if (!std.crypto.timing_safe.eql([MAC_LEN]u8, sig_decoded, expected_mac.*)) return error.Mismatch;
}

/// A present `exp` must be a finite number, and the token is expired from
/// the `exp` second on. lossyCast clamps the in-range conversion so a huge
/// value cannot panic.
pub fn checkExp(now_s: i64, exp: f64) error{ InvalidTimeClaim, Expired }!void {
    if (!std.math.isFinite(exp)) return error.InvalidTimeClaim;
    if (isExpired(now_s, std.math.lossyCast(i64, exp))) return error.Expired;
}

/// A present `nbf` must be a finite number, and the token is not valid
/// before the `nbf` second.
pub fn checkNbf(now_s: i64, nbf: f64) error{ InvalidTimeClaim, NotYetValid }!void {
    if (!std.math.isFinite(nbf)) return error.InvalidTimeClaim;
    if (now_s < std.math.lossyCast(i64, nbf)) return error.NotYetValid;
}

const HEADER_HS256_B64 = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";

fn validateCallerAlgorithm(alg: []const u8) error{UnsupportedAlg}!void {
    if (!std.mem.eql(u8, alg, "HS256")) return error.UnsupportedAlg;
}

fn isExpired(now: i64, exp: i64) bool {
    return now >= exp;
}

fn jwtSignImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    const claims_json, const secret = sdk.decodeArgs(&.{ .string, .string }, args) orelse return sdk.JSValue.undefined_val;
    if (secret.len == 0) return sdk.JSValue.undefined_val;

    const allocator = sdk.getAllocator(handle);

    const payload_b64 = encodeBase64url(allocator, claims_json) catch return sdk.JSValue.undefined_val;
    defer allocator.free(payload_b64);

    const signing_input_len = checkedJoinLen(HEADER_HS256_B64.len, 1, payload_b64.len) orelse
        return sdk.JSValue.undefined_val;
    const signing_input = allocator.alloc(u8, signing_input_len) catch return sdk.JSValue.undefined_val;
    defer allocator.free(signing_input);
    @memcpy(signing_input[0..HEADER_HS256_B64.len], HEADER_HS256_B64);
    signing_input[HEADER_HS256_B64.len] = '.';
    @memcpy(signing_input[HEADER_HS256_B64.len + 1 ..], payload_b64);

    var mac: sdk.HmacSha256Mac = undefined;
    try sdk.hmacSha256(handle, signing_input, secret, &mac);

    const sig_b64 = encodeBase64url(allocator, &mac) catch return sdk.JSValue.undefined_val;
    defer allocator.free(sig_b64);

    const total_len = checkedJoinLen(signing_input_len, 1, sig_b64.len) orelse
        return sdk.JSValue.undefined_val;
    const result = allocator.alloc(u8, total_len) catch return sdk.JSValue.undefined_val;
    defer allocator.free(result);
    @memcpy(result[0..signing_input_len], signing_input);
    result[signing_input_len] = '.';
    @memcpy(result[signing_input_len + 1 ..], sig_b64);

    return sdk.createString(handle, result) catch sdk.JSValue.undefined_val;
}

fn verifyWebhookSignatureImpl(handle: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    const payload, const secret, const sig_str = sdk.decodeArgs(&.{ .string, .string, .string }, args) orelse return sdk.JSValue.false_val;
    if (secret.len == 0) return sdk.JSValue.false_val;

    var expected_mac: sdk.HmacSha256Mac = undefined;
    try sdk.hmacSha256(handle, payload, secret, &expected_mac);
    const expected_hex = std.fmt.bytesToHex(expected_mac, .lower);

    const provided_hex = if (sig_str.len > 7 and std.mem.eql(u8, sig_str[0..7], "sha256="))
        sig_str[7..]
    else
        sig_str;

    if (provided_hex.len != expected_hex.len) return sdk.JSValue.false_val;
    return if (std.crypto.timing_safe.eql([expected_hex.len]u8, provided_hex[0..expected_hex.len].*, expected_hex))
        sdk.JSValue.true_val
    else
        sdk.JSValue.false_val;
}

fn timingSafeEqualImpl(_: *sdk.ModuleHandle, _: sdk.JSValue, args: []const sdk.JSValue) anyerror!sdk.JSValue {
    const a, const b = sdk.decodeArgs(&.{ .string, .string }, args) orelse return sdk.JSValue.false_val;
    if (a.len != b.len) return sdk.JSValue.false_val;
    return if (constTimeEqlSlice(a, b)) sdk.JSValue.true_val else sdk.JSValue.false_val;
}

fn constTimeEqlSlice(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    return std.crypto.timing_safe.compare(u8, a, b, .big) == .eq;
}

fn decodeBase64url(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const decoded_len = base64url.Decoder.calcSizeForSlice(encoded) catch return error.InvalidBase64;
    const buf = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(buf);
    base64url.Decoder.decode(buf, encoded) catch return error.InvalidBase64;
    return buf;
}

fn encodeBase64url(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const encoded_len = base64url.Encoder.calcSize(data.len);
    const buf = try allocator.alloc(u8, encoded_len);
    _ = base64url.Encoder.encode(buf, data);
    return buf;
}

fn checkedJoinLen(a: usize, b: usize, c: usize) ?usize {
    const ab = std.math.add(usize, a, b) catch return null;
    return std.math.add(usize, ab, c) catch null;
}

pub const JwtHeaderError = error{
    HeaderTooLong,
    InvalidBase64,
    InvalidJson,
    MissingAlg,
    UnsupportedAlg,
};

/// Largest JWT header we will parse. Real-world JWT headers carry `alg`,
/// `typ`, and occasionally `kid` or `cty` — well under 256 bytes encoded.
/// A 1 KiB ceiling rejects any obvious DoS via attacker-controlled headers
/// while leaving room for legitimate metadata.
const MAX_JWT_HEADER_LEN = 1024;

/// Validate that a base64url-encoded JWT header advertises the algorithm
/// we will verify against (HS256, the only `alg` the matching `jwtSign`
/// emits). Without this check the verifier would HMAC whatever it received
/// and accept tokens whose header claimed `none`, `HS512`, `RS256`, or
/// nothing at all — every classical JWT algorithm-confusion class begins
/// with the verifier failing to enforce the expected `alg`. See RFC 7519
/// §5.1 ("the `alg` Header Parameter") and RFC 8725 §3 ("Perform Algorithm
/// Verification").
///
/// Allocation failure is `error.OutOfMemory`, never a header verdict, so a
/// caller cannot mistake an exhausted allocator for a malformed token.
pub fn validateHs256Header(allocator: std.mem.Allocator, header_b64: []const u8) (JwtHeaderError || std.mem.Allocator.Error)!void {
    if (header_b64.len > MAX_JWT_HEADER_LEN) return error.HeaderTooLong;

    const decoded_len = base64url.Decoder.calcSizeForSlice(header_b64) catch return error.InvalidBase64;
    if (decoded_len > MAX_JWT_HEADER_LEN) return error.HeaderTooLong;

    const decoded = try allocator.alloc(u8, decoded_len);
    defer allocator.free(decoded);
    base64url.Decoder.decode(decoded, header_b64) catch return error.InvalidBase64;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, decoded, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidJson,
    };

    const alg_value = obj.get("alg") orelse return error.MissingAlg;
    const alg_str = switch (alg_value) {
        .string => |s| s,
        else => return error.UnsupportedAlg,
    };

    if (!std.mem.eql(u8, alg_str, "HS256")) return error.UnsupportedAlg;
}

// ---------------------------------------------------------------------------
// Tests for the pure helpers. The runtime-coupled paths (jwtVerify,
// jwtSign, parseBearer, etc.) interact with sdk.extractString and
// sdk.parseJson, which are no-op stubs in the test_shim — those need
// handler-level integration coverage, not unit tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "constTimeEqlSlice: equality, inequality, length mismatch" {
    try testing.expect(constTimeEqlSlice("abc", "abc"));
    try testing.expect(!constTimeEqlSlice("abc", "abd"));
    try testing.expect(!constTimeEqlSlice("abc", "ab"));
    try testing.expect(!constTimeEqlSlice("", "x"));
    try testing.expect(constTimeEqlSlice("", ""));

    // Differs only in the last byte — must still return false (catches an
    // accidental early-return optimisation that would re-introduce a
    // timing oracle).
    const a = "0123456789abcdef0123456789abcdee";
    const b = "0123456789abcdef0123456789abcdef";
    try testing.expect(!constTimeEqlSlice(a, b));
}

test "decodeBase64url rejects `=` padding" {
    try testing.expectError(error.InvalidBase64, decodeBase64url(testing.allocator, "abc="));
    try testing.expectError(error.InvalidBase64, decodeBase64url(testing.allocator, "abc=="));
    try testing.expectError(error.InvalidBase64, decodeBase64url(testing.allocator, "===="));
    try testing.expectError(error.InvalidBase64, decodeBase64url(testing.allocator, "a=b"));
}

test "base64url encode/decode round-trip for arbitrary bytes" {
    const allocator = testing.allocator;
    const inputs = [_][]const u8{
        "",
        "f",
        "fo",
        "foo",
        "foob",
        "fooba",
        "foobar",
        "Many hands make light work.",
    };
    for (inputs) |input| {
        const encoded = try encodeBase64url(allocator, input);
        defer allocator.free(encoded);

        // base64url uses `-` and `_` instead of `+` and `/`, and no `=`.
        for (encoded) |c| {
            try testing.expect(c != '+' and c != '/' and c != '=');
        }

        const decoded = try decodeBase64url(allocator, encoded);
        defer allocator.free(decoded);
        try testing.expectEqualSlices(u8, input, decoded);
    }
}

test "checkedJoinLen rejects overflow" {
    try testing.expectEqual(@as(?usize, 6), checkedJoinLen(1, 2, 3));
    try testing.expect(checkedJoinLen(std.math.maxInt(usize), 1, 0) == null);
    try testing.expect(checkedJoinLen(std.math.maxInt(usize) - 1, 1, 1) == null);
}

test "validateCallerAlgorithm accepts only HS256" {
    try validateCallerAlgorithm("HS256");
    try testing.expectError(error.UnsupportedAlg, validateCallerAlgorithm("HS512"));
    try testing.expectError(error.UnsupportedAlg, validateCallerAlgorithm("none"));
    try testing.expectError(error.UnsupportedAlg, validateCallerAlgorithm("hs256"));
}

test "isExpired rejects tokens at exp boundary" {
    try testing.expect(!isExpired(99, 100));
    try testing.expect(isExpired(100, 100));
    try testing.expect(isExpired(101, 100));
}

test "decodeBase64url requires unpadded base64url and rejects `=`" {
    const allocator = testing.allocator;
    const unpadded = "Zm9v";
    const decoded = try decodeBase64url(allocator, unpadded);
    defer allocator.free(decoded);
    try testing.expectEqualStrings("foo", decoded);

    try testing.expectError(error.InvalidBase64, decodeBase64url(allocator, "Zm9v=="));
    try testing.expectError(error.InvalidBase64, validateHs256Header(allocator, "eyJhbGciOiJIUzI1NiJ9="));
    const expected_mac: [MAC_LEN]u8 = @splat(0);
    try testing.expectError(error.InvalidEncoding, checkHs256Signature("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", &expected_mac));
}

// ---------------------------------------------------------------------------
// validateHs256Header — guards against JWT algorithm-confusion bugs. The
// previous jwtVerifyImpl never read the header and would HMAC any token
// whose three dot-separated segments parsed, so a forged header that
// claimed `alg=none`, `alg=HS512`, or omitted `alg` slipped through as
// long as the signature happened to match the supplied secret. These
// tests pin the verifier to HS256 explicitly.
// ---------------------------------------------------------------------------

fn headerForTest(allocator: std.mem.Allocator, json: []const u8) ![]u8 {
    return encodeBase64url(allocator, json);
}

test "validateHs256Header accepts a real HS256 header" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}");
    defer allocator.free(header);
    try validateHs256Header(allocator, header);
}

test "validateHs256Header accepts the canonical jwtSign header verbatim" {
    // jwtSign emits HEADER_HS256_B64 verbatim; the verifier must accept it.
    try validateHs256Header(testing.allocator, HEADER_HS256_B64);
}

test "validateHs256Header rejects alg=none" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"none\"}");
    defer allocator.free(header);
    try testing.expectError(error.UnsupportedAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects alg=HS512" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"HS512\"}");
    defer allocator.free(header);
    try testing.expectError(error.UnsupportedAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects alg=RS256 (would otherwise enable HMAC-with-public-key confusion downstream)" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"RS256\"}");
    defer allocator.free(header);
    try testing.expectError(error.UnsupportedAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects missing alg" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"typ\":\"JWT\"}");
    defer allocator.free(header);
    try testing.expectError(error.MissingAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects non-string alg" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":42}");
    defer allocator.free(header);
    try testing.expectError(error.UnsupportedAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects non-object JSON" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "\"not an object\"");
    defer allocator.free(header);
    try testing.expectError(error.InvalidJson, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects malformed JSON inside the base64" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{not json");
    defer allocator.free(header);
    try testing.expectError(error.InvalidJson, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects invalid base64url" {
    // The character `!` is not in the base64url alphabet.
    try testing.expectError(error.InvalidBase64, validateHs256Header(testing.allocator, "!!!!"));
}

test "validateHs256Header rejects oversized headers" {
    // 2 KiB of `A`s — past the 1 KiB ceiling.
    const allocator = testing.allocator;
    const huge = try allocator.alloc(u8, MAX_JWT_HEADER_LEN + 1);
    defer allocator.free(huge);
    @memset(huge, 'A');
    try testing.expectError(error.HeaderTooLong, validateHs256Header(allocator, huge));
}

test "validateHs256Header is case-sensitive on alg value" {
    // RFC 7518 §3.1 defines `alg` values as case-sensitive strings; "hs256"
    // is not a valid alias for "HS256".
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"hs256\"}");
    defer allocator.free(header);
    try testing.expectError(error.UnsupportedAlg, validateHs256Header(allocator, header));
}

test "validateHs256Header rejects duplicate alg header" {
    const allocator = testing.allocator;
    const header = try headerForTest(allocator, "{\"alg\":\"none\",\"alg\":\"HS256\"}");
    defer allocator.free(header);
    try testing.expectError(error.InvalidJson, validateHs256Header(allocator, header));
}

const test_handle: *sdk.ModuleHandle = @ptrFromInt(8);

test "test shim HMAC-SHA256 matches RFC 4231 test case 2" {
    var mac: [MAC_LEN]u8 = undefined;
    try sdk.hmacSha256(test_handle, "what do ya want for nothing?", "Jefe", &mac);
    const hex = std.fmt.bytesToHex(mac, .lower);
    try testing.expectEqualStrings("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", &hex);
}

test "checkExp expires a token from the exp second on" {
    try checkExp(1_699_999_999, 1_700_000_000);
    try testing.expectError(error.Expired, checkExp(1_700_000_000, 1_700_000_000));
    try testing.expectError(error.Expired, checkExp(1_700_000_000, 1.0));
    try testing.expectError(error.InvalidTimeClaim, checkExp(1_700_000_000, std.math.inf(f64)));
}

test "checkNbf accepts a token from the nbf second on" {
    try checkNbf(1_700_000_000, 1_700_000_000);
    try testing.expectError(error.NotYetValid, checkNbf(1_700_000_000, 1_700_000_001));
    try testing.expectError(error.InvalidTimeClaim, checkNbf(1_700_000_000, std.math.nan(f64)));
}
