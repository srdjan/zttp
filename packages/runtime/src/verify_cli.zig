//! `zttp verify <url>` - slice 1 of proof receipts. Third-party verifier
//! that anyone (CI, security scanner, partner integration, MCP host) can run
//! against any deployed zttp endpoint to confirm the contract claims it
//! returns are signed by whoever holds the build's private key.
//!
//! The `Zttp-Attest` response header holds only `sha256=<hex>`, the SHA-256 of
//! the compact JWS. The verifier fetches the JWS from `/.well-known/zttp-attest`
//! and checks that it matches the digest.
//!
//! Trust posture for slice 1: the JWS protected header carries the full
//! Ed25519 public key. The verifier validates the signature against that
//! embedded key, prints the key fingerprint, and (with `--trust-key <hex>`)
//! can pin against a known fingerprint. Identity binding lands in slice 2
//! (well-known endpoint plus transparency log).

const std = @import("std");
const writeAllFd = @import("posix_util.zig").writeAllFd;
const envelope = @import("attest/envelope.zig");
const attest_header_strings = @import("attest/header_strings.zig");
const well_known = @import("attest/well_known.zig");
const fetch_deadline = @import("fetch_deadline.zig");
const FetchDeadline = fetch_deadline.FetchDeadline;
const OutboundIo = @import("outbound_io.zig").OutboundIo;

pub const exit_ok: u8 = 0;
pub const exit_arg_error: u8 = 1;
pub const exit_not_attested: u8 = 2;
pub const exit_signature_invalid: u8 = 3;
pub const exit_key_mismatch: u8 = 4;
pub const exit_http_error: u8 = 5;
pub const exit_build_too_old: u8 = 6;

pub const Options = struct {
    url: []const u8,
    trust_key_fingerprint_hex: ?[]const u8 = null,
    max_build_age_seconds: ?u64 = null,
    /// Optional wall-clock override (unix seconds). Production leaves this null
    /// so `run` reads `std.Io.Clock.real`; tests inject a deterministic timestamp.
    now_unix: ?i64 = null,
    json_output: bool = false,
    /// The budget of each of the two requests. Tests shorten it.
    fetch_timeout_ms: u32 = fetch_deadline.default_timeout_ms,
};

/// Parse a non-negative build-age duration in seconds. Accepts plain integer
/// seconds (`3600`) or an integer with a single unit suffix (`s`, `m`, `h`, `d`,
/// case-insensitive). Rejects empty, negative, fractional, unknown-unit, or
/// overflowing values.
pub fn parseDurationSeconds(str: []const u8) error{InvalidMaxBuildAge}!u64 {
    if (str.len == 0) return error.InvalidMaxBuildAge;
    var num_end: usize = 0;
    for (str, 0..) |c, i| {
        if (c >= '0' and c <= '9') {
            num_end = i + 1;
        } else {
            break;
        }
    }
    if (num_end == 0) return error.InvalidMaxBuildAge;

    const num = std.fmt.parseInt(u64, str[0..num_end], 10) catch return error.InvalidMaxBuildAge;
    const suffix = str[num_end..];
    const multiplier: u64 = if (suffix.len == 0)
        1
    else if (std.ascii.eqlIgnoreCase(suffix, "s"))
        1
    else if (std.ascii.eqlIgnoreCase(suffix, "m"))
        std.time.s_per_min
    else if (std.ascii.eqlIgnoreCase(suffix, "h"))
        std.time.s_per_hour
    else if (std.ascii.eqlIgnoreCase(suffix, "d"))
        std.time.s_per_day
    else
        return error.InvalidMaxBuildAge;

    return std.math.mul(u64, num, multiplier) catch return error.InvalidMaxBuildAge;
}

pub fn parseArgs(argv: []const []const u8) !Options {
    var url: ?[]const u8 = null;
    var trust_key: ?[]const u8 = null;
    var max_build_age_seconds: ?u64 = null;
    var json_output = false;

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--trust-key")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            trust_key = argv[i];
        } else if (std.mem.startsWith(u8, arg, "--trust-key=")) {
            // Accept the `--trust-key=<hex>` form for parity with expert/deploy.
            trust_key = arg["--trust-key=".len..];
        } else if (std.mem.eql(u8, arg, "--max-build-age")) {
            i += 1;
            if (i >= argv.len) return error.MissingArgument;
            max_build_age_seconds = try parseDurationSeconds(argv[i]);
        } else if (std.mem.startsWith(u8, arg, "--max-build-age=")) {
            max_build_age_seconds = try parseDurationSeconds(arg["--max-build-age=".len..]);
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_output = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            if (url != null) return error.TooManyArguments;
            url = arg;
        } else {
            return error.UnknownArgument;
        }
    }

    const resolved_url = url orelse return error.MissingArgument;
    if (trust_key) |k| {
        if (k.len != 64) return error.InvalidTrustKey;
        for (k) |c| {
            if (!std.ascii.isHex(c)) return error.InvalidTrustKey;
        }
    }
    return .{
        .url = resolved_url,
        .trust_key_fingerprint_hex = trust_key,
        .max_build_age_seconds = max_build_age_seconds,
        .json_output = json_output,
    };
}

pub fn printHelp() !void {
    const help =
        \\zttp verify <url> [--trust-key <hex>] [--max-build-age <duration>] [--json]
        \\
        \\Fetches the URL and reads the Zttp-Attest response header, a SHA-256
        \\digest. Fetches the signed receipt from /.well-known/zttp-attest on the
        \\same origin and checks that it matches the digest. Validates its Ed25519
        \\signature against the embedded public key. Prints the signed
        \\contract claims on success. Without --trust-key the endpoint supplies the
        \\key, so the signer is not authenticated and the output says so.
        \\
        \\Options:
        \\  --trust-key <hex>           64-char SHA-256 fingerprint of the expected public
        \\                              key. Fails (exit 4) on mismatch.
        \\  --max-build-age <duration>  Maximum allowed age of signedAt against current
        \\                              time. Accepts integer seconds or a duration with
        \\                              s, m, h, or d suffix (e.g. 3600, 30m, 24h, 7d).
        \\                              Fails (exit 6) if stale, missing/<=0, or future.
        \\  --json                      Emit the claims as a single JSON object on stdout.
        \\
        \\Exit codes:
        \\  0  signature valid (key pinned only when --trust-key matched)
        \\  1  argument error
        \\  2  endpoint did not return Zttp-Attest header
        \\  3  signature does not validate, receipt does not match the header digest,
        \\     or receipt format is not supported
        \\  4  key fingerprint does not match --trust-key
        \\  5  HTTP-level error (DNS, connect, status >= 400, including the receipt fetch)
        \\  6  attestation build age exceeds --max-build-age, or signedAt is missing/future
        \\
    ;
    try writeAllFd(std.c.STDOUT_FILENO, help);
}

const OutputSink = struct {
    allocator: std.mem.Allocator,
    stdout_buf: ?*std.ArrayList(u8) = null,
    stderr_buf: ?*std.ArrayList(u8) = null,

    fn writeStdout(self: *const OutputSink, bytes: []const u8) !void {
        if (self.stdout_buf) |buf| {
            try buf.appendSlice(self.allocator, bytes);
            return;
        }
        try writeAllFd(std.c.STDOUT_FILENO, bytes);
    }

    fn writeStderr(self: *const OutputSink, msg: []const u8) void {
        if (self.stderr_buf) |buf| {
            buf.appendSlice(self.allocator, msg) catch {};
            return;
        }
        _ = std.c.write(std.c.STDERR_FILENO, msg.ptr, msg.len);
    }

    fn writeStderrFmt(self: *const OutputSink, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.writeStderr(line);
    }
};

const BuildAgeError = error{
    MissingTimestamp,
    FutureTimestamp,
    BuildTooOld,
};

fn checkBuildAge(signed_at_unix: i64, now_unix: i64, max_build_age_seconds: u64) BuildAgeError!void {
    if (signed_at_unix <= 0) return error.MissingTimestamp;
    if (signed_at_unix > now_unix) return error.FutureTimestamp;
    const age: u64 = @intCast(@as(i128, now_unix) - @as(i128, signed_at_unix));
    if (age > max_build_age_seconds) return error.BuildTooOld;
}

pub fn run(allocator: std.mem.Allocator, opts: Options) !u8 {
    return runCaptured(allocator, opts, null, null);
}

fn runCaptured(
    allocator: std.mem.Allocator,
    opts: Options,
    stdout_buf: ?*std.ArrayList(u8),
    stderr_buf: ?*std.ArrayList(u8),
) !u8 {
    const sink = OutputSink{
        .allocator = allocator,
        .stdout_buf = stdout_buf,
        .stderr_buf = stderr_buf,
    };

    var outbound = OutboundIo.init(allocator);
    defer outbound.deinit();

    const uri = parseHttpUri(opts.url) catch |err| return reportFetchError(&sink, err, opts.fetch_timeout_ms);

    var client = std.http.Client{ .allocator = allocator, .io = outbound.io() };
    defer client.deinit();

    const header_value = fetchBounded(allocator, &client, &outbound, uri, opts.fetch_timeout_ms, &.{}, .attest_header) catch |err|
        return reportFetchError(&sink, err, opts.fetch_timeout_ms);
    defer allocator.free(header_value);
    // The old header form holds a JWS; refuse it before the document fetch.
    if (!std.mem.startsWith(u8, header_value, attest_header_strings.attest_digest_prefix)) {
        sink.writeStderr(verificationFailureMessage(error.UnsupportedAttestationVersion) orelse "verify: attestation format is not supported\n");
        return exit_signature_invalid;
    }
    // A cached document from an earlier deployment would not match the digest.
    const no_cache: []const std.http.Header = &.{.{ .name = "cache-control", .value = "no-cache" }};
    const document_body = fetchBounded(allocator, &client, &outbound, documentUri(uri), opts.fetch_timeout_ms, no_cache, .body) catch |err|
        return reportFetchError(&sink, err, opts.fetch_timeout_ms);
    defer allocator.free(document_body);

    const attest_jws = attestationFromDocument(allocator, header_value, document_body) catch |err| {
        if (verificationFailureMessage(err)) |message| sink.writeStderr(message) else sink.writeStderrFmt("verify: {t}\n", .{err});
        return exit_signature_invalid;
    };
    defer allocator.free(attest_jws);

    var result = envelope.verify(allocator, attest_jws) catch |err| {
        if (verificationFailureMessage(err)) |message|
            sink.writeStderr(message)
        else
            sink.writeStderrFmt("verify: signature verification failed: {t}\n", .{err});
        return exit_signature_invalid;
    };
    defer result.deinit();

    // Reaching the output with a pin means the fingerprint matched.
    const pinned = opts.trust_key_fingerprint_hex != null;
    if (opts.trust_key_fingerprint_hex) |expected| {
        // Hex is case-insensitive, so compare case-insensitively: an uppercase
        // or mixed-case --trust-key copy of the (lowercase) fingerprint must
        // still match. A genuinely different key still fails closed.
        if (!std.ascii.eqlIgnoreCase(expected, &result.fingerprint_hex)) {
            sink.writeStderrFmt(
                "verify: key fingerprint does not match --trust-key\n  expected: {s}\n  actual:   {s}\n",
                .{ expected, result.fingerprint_hex },
            );
            return exit_key_mismatch;
        }
    }

    if (opts.max_build_age_seconds) |max_age| {
        const now_unix: i64 = opts.now_unix orelse @intCast(@divTrunc(std.Io.Clock.real.now(outbound.io()).toNanoseconds(), std.time.ns_per_s));
        checkBuildAge(result.claims.signed_at_unix, now_unix, max_age) catch |err| {
            switch (err) {
                error.MissingTimestamp => sink.writeStderrFmt(
                    "verify: attestation has no valid signedAt timestamp (got {d})\n",
                    .{result.claims.signed_at_unix},
                ),
                error.FutureTimestamp => sink.writeStderrFmt(
                    "verify: attestation signedAt timestamp ({d}) is in the future (now: {d})\n",
                    .{ result.claims.signed_at_unix, now_unix },
                ),
                error.BuildTooOld => {
                    const age: u64 = @intCast(@as(i128, now_unix) - @as(i128, result.claims.signed_at_unix));
                    sink.writeStderrFmt(
                        "verify: attestation build age ({d}s) exceeds --max-build-age ({d}s)\n",
                        .{ age, max_age },
                    );
                },
            }
            return exit_build_too_old;
        };
    }

    if (opts.json_output) {
        const out = try renderClaimsJson(allocator, opts.url, &result, pinned);
        defer allocator.free(out);
        try sink.writeStdout(out);
    } else {
        const out = try renderClaimsHuman(allocator, opts.url, &result, pinned);
        defer allocator.free(out);
        try sink.writeStdout(out);
    }
    return exit_ok;
}

fn verificationFailureMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AttestationDigestMismatch => "verify: the attestation document does not match the response header\n",
        error.MalformedAttestationDocument => "verify: the attestation document is malformed\n",
        error.UnsupportedRuntimeAuthority => "verify: attestation claims retired runtime authority\n",
        error.UnsupportedAttestationVersion => "verify: attestation format is not supported; rebuild the artifact with this zttp version\n",
        else => null,
    };
}

fn reportFetchError(sink: *const OutputSink, err: anyerror, timeout_ms: u32) u8 {
    switch (err) {
        error.TimedOut, error.Timeout => sink.writeStderrFmt("verify: request timed out after {d} ms\n", .{timeout_ms}),
        error.UnsupportedScheme => sink.writeStderr("verify: only http and https URLs are supported\n"),
        error.NotAttested => sink.writeStderr("verify: endpoint did not return Zttp-Attest header\n"),
        error.HttpStatus => sink.writeStderr("verify: HTTP request returned non-2xx status\n"),
        else => sink.writeStderrFmt("verify: request failed: {t}\n", .{err}),
    }
    return switch (err) {
        error.UnsupportedScheme => exit_arg_error,
        error.NotAttested => exit_not_attested,
        else => exit_http_error,
    };
}

fn parseHttpUri(url: []const u8) error{UnsupportedScheme}!std.Uri {
    const uri = std.Uri.parse(url) catch return error.UnsupportedScheme;
    if (!std.mem.eql(u8, uri.scheme, "http") and !std.mem.eql(u8, uri.scheme, "https")) {
        return error.UnsupportedScheme;
    }
    return uri;
}

/// What a bounded GET returns.
const Answer = enum {
    /// The `Zttp-Attest` header value (`sha256=<hex>`). The body is never read.
    attest_header,
    /// The body, at most `max_document_bytes`.
    body,
};

/// Longest `/.well-known/zttp-attest` body the verifier reads.
const max_document_bytes: usize = 8 * 1024 * 1024;

/// GET `uri` without redirects under one fetch deadline of `timeout_ms`, which
/// bounds the connect, the TLS handshake, and the exchange. Return an owned copy
/// of the answer. A request that passes the deadline fails with `error.TimedOut`;
/// a connect that passes it fails with `error.Timeout`. `reportFetchError` treats both alike.
fn fetchBounded(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    backend: *OutboundIo,
    uri: std.Uri,
    timeout_ms: u32,
    extra_headers: []const std.http.Header,
    answer: Answer,
) ![]u8 {
    var deadline: FetchDeadline = .{ .timeout_ms = timeout_ms, .io = client.io };
    try backend.beginFetch(&deadline);
    var req = client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .extra_headers = extra_headers,
    }) catch |err| {
        backend.endFetch();
        return if (deadline.expired()) error.TimedOut else err;
    };
    defer req.deinit();
    // Runs before `req.deinit`, so the watchdog stops before the connection closes.
    defer backend.endFetch();
    if (!deadline.isArmed()) return error.DeadlineUnavailable;

    const value = readAnswer(allocator, &req, answer) catch |err|
        return if (deadline.expired()) error.TimedOut else err;
    // The watchdog's shutdown ends a body like a clean close: refuse a cut body.
    if (deadline.expired()) {
        allocator.free(value);
        return error.TimedOut;
    }
    return value;
}

fn readAnswer(allocator: std.mem.Allocator, req: *std.http.Client.Request, answer: Answer) ![]u8 {
    try req.sendBodiless();
    var response = try req.receiveHead(&.{});

    const status = @backingInt(response.head.status);
    if (status < 200 or status >= 300) return error.HttpStatus;

    switch (answer) {
        .attest_header => {
            var it = response.head.iterateHeaders();
            while (it.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, attest_header_strings.header_name_attest)) {
                    return allocator.dupe(u8, header.value);
                }
            }
            return error.NotAttested;
        },
        .body => {
            var body_transfer: [4096]u8 = undefined;
            var decompress: std.http.Decompress = undefined;
            var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var reader = response.readerDecompressing(&body_transfer, &decompress, &decompress_buf);
            return reader.allocRemaining(allocator, .limited(max_document_bytes));
        },
    }
}

/// The URI of `/.well-known/zttp-attest` at the scheme, host, and port of `uri`.
fn documentUri(uri: std.Uri) std.Uri {
    var document_uri = uri;
    document_uri.path = .{ .raw = well_known.route_path };
    document_uri.query = null;
    document_uri.fragment = null;
    return document_uri;
}

/// Check the well-known document against the `Zttp-Attest` digest and return an
/// owned copy of its JWS. The header must be `sha256=<hex>`. Any other form
/// (the old JWS header) and any document `v` other than `envelope.version_tag`
/// is an unsupported version. The document JWS must hash to the header digest.
pub fn attestationFromDocument(
    allocator: std.mem.Allocator,
    header_value: []const u8,
    document_body: []const u8,
) (std.mem.Allocator.Error || error{ UnsupportedAttestationVersion, AttestationDigestMismatch, MalformedAttestationDocument })![]u8 {
    if (!std.mem.startsWith(u8, header_value, attest_header_strings.attest_digest_prefix)) return error.UnsupportedAttestationVersion;

    const Document = struct { v: []const u8, attest: []const u8 };
    var parsed = std.json.parseFromSlice(Document, allocator, document_body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedAttestationDocument,
    };
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.v, envelope.version_tag)) return error.UnsupportedAttestationVersion;

    const expected = try attest_header_strings.attestDigest(allocator, parsed.value.attest);
    defer allocator.free(expected);
    if (!std.mem.eql(u8, expected, header_value)) return error.AttestationDigestMismatch;
    return allocator.dupe(u8, parsed.value.attest);
}

fn renderClaimsHuman(
    allocator: std.mem.Allocator,
    url: []const u8,
    result: *const envelope.VerifyResult,
    pinned: bool,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        allocator,
        \\{s}: {s}
        \\{s}  signed_at is the signer's own claim; no host is bound to this claim.
        \\  This checks provenance, not proof. The endpoint returns a signed
        \\  claim about an artifact; it does not return the artifact. Nothing
        \\  here reconstructed an obligation or checked a derivation, so no
        \\  proof or policy acceptance is reported. For that, check the
        \\  artifact itself: `zttp proofs verify <bundle-dir> --require-proof`.
        \\
        \\  key fingerprint:  {s}
        \\  compiler version: {s}
        \\  signed at:        {d} (unix)
        \\  contract sha256:  {s}
        \\  bytecode sha256:  {s}
        \\  executable root:  {s}
        \\  policy sha256:    {s}
        \\  capability hash:  {s}
        \\  routes count:     {d}
        \\  claimed chips:    {s}
        \\  guarded categories: {s}
        \\  durable workflow: proof={s}, retrySafe={s}, idempotent={s}, faultCovered={s}
        \\
    ,
        .{
            if (pinned) "Signature verified" else "Signature valid against the key the endpoint supplied (key not pinned)",
            url,
            if (pinned) "" else "  pin it with --trust-key <fingerprint>\n",
            &result.fingerprint_hex,
            result.claims.compiler_version,
            result.claims.signed_at_unix,
            result.claims.contract_sha256,
            result.claims.bytecode_sha256,
            result.claims.executable_root_sha256,
            result.claims.policy_sha256,
            result.claims.capability_hash,
            result.claims.routes_count,
            if (result.claims.property_summary.len > 0) result.claims.property_summary else "(none)",
            if (result.claims.guarded_categories.len > 0) result.claims.guarded_categories else "(none)",
            "none",
            "false",
            "false",
            "false",
        },
    );
}

fn renderClaimsJson(allocator: std.mem.Allocator, url: []const u8, result: *const envelope.VerifyResult, pinned: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var json: std.json.Stringify = .{ .writer = &aw.writer };

    try json.beginObject();
    try json.objectField("url");
    try json.write(url);
    try json.objectField("keyFingerprint");
    try json.write(&result.fingerprint_hex);
    try json.objectField("compilerVersion");
    try json.write(result.claims.compiler_version);
    try json.objectField("signedAt");
    try json.write(result.claims.signed_at_unix);
    try json.objectField("contractSha256");
    try json.write(result.claims.contract_sha256);
    try json.objectField("bytecodeSha256");
    try json.write(result.claims.bytecode_sha256);
    try json.objectField("executableRootSha256");
    try json.write(result.claims.executable_root_sha256);
    // What this command established, named so a consumer of the JSON cannot
    // read a signature check as an acceptance. The endpoint returns a claim,
    // not the bytes, so the semantic states stay out of reach here.
    try json.objectField("assurance");
    try json.write("provenance_only");
    // False means the signer was not authenticated: the key came from the endpoint.
    try json.objectField("keyPinned");
    try json.write(pinned);
    try json.objectField("policySha256");
    try json.write(result.claims.policy_sha256);
    try json.objectField("capabilityHash");
    try json.write(result.claims.capability_hash);
    try json.objectField("coreProfileId");
    try json.write(result.claims.core_profile_id);
    try json.objectField("coreGrammarSha256");
    try json.write(result.claims.core_grammar_sha256);
    try json.objectField("semanticsSha256");
    try json.write(result.claims.semantics_sha256);
    try json.objectField("routesCount");
    try json.write(result.claims.routes_count);
    try json.objectField("propertySummary");
    try json.write(result.claims.property_summary);
    try json.objectField("guardedCategories");
    try json.write(result.claims.guarded_categories);
    try json.endObject();
    try aw.writer.writeByte('\n');

    return try allocator.dupe(u8, aw.writer.buffered());
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "parseArgs: url only" {
    const opts = try parseArgs(&.{"http://example.com/"});
    try std.testing.expectEqualStrings("http://example.com/", opts.url);
    try std.testing.expect(opts.trust_key_fingerprint_hex == null);
    try std.testing.expect(!opts.json_output);
}

test "parseArgs: url with --json and --trust-key" {
    const opts = try parseArgs(&.{
        "https://example.com/api",
        "--json",
        "--trust-key",
        &@as([64:0]u8, @splat('a')),
    });
    try std.testing.expectEqualStrings("https://example.com/api", opts.url);
    try std.testing.expect(opts.json_output);
    try std.testing.expectEqualStrings(&@as([64:0]u8, @splat('a')), opts.trust_key_fingerprint_hex.?);
}

test "parseArgs: missing url errors" {
    try std.testing.expectError(error.MissingArgument, parseArgs(&.{}));
    try std.testing.expectError(error.MissingArgument, parseArgs(&.{"--json"}));
}

test "parseArgs: trust-key must be 64 hex chars" {
    try std.testing.expectError(error.InvalidTrustKey, parseArgs(&.{ "http://x", "--trust-key", "tooShort" }));
    try std.testing.expectError(error.InvalidTrustKey, parseArgs(&.{ "http://x", "--trust-key", &@as([64:0]u8, @splat('z')) }));
}

test "parseArgs: --help signals via error" {
    try std.testing.expectError(error.HelpRequested, parseArgs(&.{"--help"}));
}

test "parseArgs: rejects multiple positional args" {
    try std.testing.expectError(error.TooManyArguments, parseArgs(&.{ "http://a", "http://b" }));
}

test "the predecessor attestation error tells the caller to rebuild" {
    const message = verificationFailureMessage(error.UnsupportedAttestationVersion) orelse
        return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, message, "rebuild") != null);
}

test "retired attestation claims have an exact verification message" {
    const message = verificationFailureMessage(error.UnsupportedRuntimeAuthority) orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(
        "verify: attestation claims retired runtime authority\n",
        message,
    );
}

test "renderClaimsJson uses JSON string escaping" {
    const testing = std.testing;

    var result = envelope.VerifyResult{
        .claims = .{
            .contract_sha256 = &@as([64:0]u8, @splat('a')),
            .bytecode_sha256 = &@as([64:0]u8, @splat('b')),
            .policy_sha256 = &@as([64:0]u8, @splat('c')),
            .capability_hash = &@as([64:0]u8, @splat('d')),
            .core_profile_id = "zts-model-1",
            .core_grammar_sha256 = &@as([64:0]u8, @splat('1')),
            .semantics_sha256 = &@as([64:0]u8, @splat('2')),
            .compiler_version = "zttp\"dev\\test",
            .signed_at_unix = 1_700_000_000,
            .property_summary = "quote\" slash\\ newline\n",
            .guarded_categories = "env,cache",
            .routes_count = 2,
        },
        .public_key = @as([std.crypto.sign.Ed25519.PublicKey.encoded_length]u8, @splat(0)),
        .fingerprint_hex = @splat('f'),
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer result.deinit();

    const out = try renderClaimsJson(testing.allocator, "https://example.test/a?x=\"y\"", &result, false);
    defer testing.allocator.free(out);

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    defer parsed.deinit();
    const root = parsed.value.object;

    try testing.expectEqualStrings("https://example.test/a?x=\"y\"", root.get("url").?.string);
    try testing.expectEqualStrings("zttp\"dev\\test", root.get("compilerVersion").?.string);
    try testing.expectEqualStrings("zts-model-1", root.get("coreProfileId").?.string);
    try testing.expect(root.get("frontendProfileId") == null);
    try testing.expect(root.get("frontendGrammarSha256") == null);
    try testing.expectEqualStrings("quote\" slash\\ newline\n", root.get("propertySummary").?.string);
    try testing.expectEqualStrings("env,cache", root.get("guardedCategories").?.string);
    try testing.expectEqualStrings("provenance_only", root.get("assurance").?.string);
    try testing.expect(!root.get("keyPinned").?.bool);
    try testing.expect(root.get("propertySummary").? == .string);
    try testing.expect(root.get("durableWorkflowProofLevel") == null);
    try testing.expect(root.get("durableWorkflowRetrySafe") == null);
    try testing.expect(root.get("durableWorkflowIdempotent") == null);
    try testing.expect(root.get("durableWorkflowFaultCovered") == null);
    try testing.expectEqual(@as(i64, 1_700_000_000), root.get("signedAt").?.integer);
    try testing.expectEqual(@as(i64, 2), root.get("routesCount").?.integer);
    try testing.expect(std.mem.find(u8, out, "\\\"") != null);
    try testing.expect(std.mem.endsWith(u8, out, "\n"));
}

test "renderClaimsHuman keeps static guarded categories separate from claimed chips" {
    const testing = std.testing;
    var result = envelope.VerifyResult{
        .claims = .{
            .contract_sha256 = &@as([64:0]u8, @splat('a')),
            .bytecode_sha256 = &@as([64:0]u8, @splat('b')),
            .policy_sha256 = &@as([64:0]u8, @splat('c')),
            .capability_hash = &@as([64:0]u8, @splat('d')),
            .core_profile_id = "zts-model-1",
            .core_grammar_sha256 = &@as([64:0]u8, @splat('1')),
            .semantics_sha256 = &@as([64:0]u8, @splat('2')),
            .compiler_version = "test",
            .signed_at_unix = 7,
            .property_summary = "pure",
            .guarded_categories = "",
            .routes_count = 1,
        },
        .public_key = @as([std.crypto.sign.Ed25519.PublicKey.encoded_length]u8, @splat(0)),
        .fingerprint_hex = @splat('f'),
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer result.deinit();

    const out = try renderClaimsHuman(testing.allocator, "https://example.test", &result, false);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "Signature valid against the key the endpoint supplied (key not pinned): https://example.test\n" ++
            "  pin it with --trust-key <fingerprint>\n" ++
            "  signed_at is the signer's own claim; no host is bound to this claim.\n" ++
            "  This checks provenance, not proof. The endpoint returns a signed\n" ++
            "  claim about an artifact; it does not return the artifact. Nothing\n" ++
            "  here reconstructed an obligation or checked a derivation, so no\n" ++
            "  proof or policy acceptance is reported. For that, check the\n" ++
            "  artifact itself: `zttp proofs verify <bundle-dir> --require-proof`.\n" ++
            "\n" ++
            "  key fingerprint:  " ++ &@as([64:0]u8, @splat('f')) ++ "\n" ++
            "  compiler version: test\n" ++
            "  signed at:        7 (unix)\n" ++
            "  contract sha256:  " ++ &@as([64:0]u8, @splat('a')) ++ "\n" ++
            "  bytecode sha256:  " ++ &@as([64:0]u8, @splat('b')) ++ "\n" ++
            "  executable root:  " ++ &@as([64:0]u8, @splat('0')) ++ "\n" ++
            "  policy sha256:    " ++ &@as([64:0]u8, @splat('c')) ++ "\n" ++
            "  capability hash:  " ++ &@as([64:0]u8, @splat('d')) ++ "\n" ++
            "  routes count:     1\n" ++
            "  claimed chips:    pure\n" ++
            "  guarded categories: (none)\n" ++
            "  durable workflow: proof=none, retrySafe=false, idempotent=false, faultCovered=false\n",
        out,
    );

    result.claims.guarded_categories = "env,egress,cache,sql";
    const guarded = try renderClaimsHuman(testing.allocator, "https://example.test", &result, false);
    defer testing.allocator.free(guarded);
    try testing.expectEqualStrings(
        "Signature valid against the key the endpoint supplied (key not pinned): https://example.test\n" ++
            "  pin it with --trust-key <fingerprint>\n" ++
            "  signed_at is the signer's own claim; no host is bound to this claim.\n" ++
            "  This checks provenance, not proof. The endpoint returns a signed\n" ++
            "  claim about an artifact; it does not return the artifact. Nothing\n" ++
            "  here reconstructed an obligation or checked a derivation, so no\n" ++
            "  proof or policy acceptance is reported. For that, check the\n" ++
            "  artifact itself: `zttp proofs verify <bundle-dir> --require-proof`.\n" ++
            "\n" ++
            "  key fingerprint:  " ++ &@as([64:0]u8, @splat('f')) ++ "\n" ++
            "  compiler version: test\n" ++
            "  signed at:        7 (unix)\n" ++
            "  contract sha256:  " ++ &@as([64:0]u8, @splat('a')) ++ "\n" ++
            "  bytecode sha256:  " ++ &@as([64:0]u8, @splat('b')) ++ "\n" ++
            "  executable root:  " ++ &@as([64:0]u8, @splat('0')) ++ "\n" ++
            "  policy sha256:    " ++ &@as([64:0]u8, @splat('c')) ++ "\n" ++
            "  capability hash:  " ++ &@as([64:0]u8, @splat('d')) ++ "\n" ++
            "  routes count:     1\n" ++
            "  claimed chips:    pure\n" ++
            "  guarded categories: env,egress,cache,sql\n" ++
            "  durable workflow: proof=none, retrySafe=false, idempotent=false, faultCovered=false\n",
        guarded,
    );
}

test "renderClaimsHuman renders in full past 4096 bytes" {
    const testing = std.testing;
    const long = try testing.allocator.alloc(u8, 5000);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var result = envelope.VerifyResult{
        .claims = .{
            .contract_sha256 = &@as([64:0]u8, @splat('a')),
            .bytecode_sha256 = &@as([64:0]u8, @splat('b')),
            .policy_sha256 = &@as([64:0]u8, @splat('c')),
            .capability_hash = &@as([64:0]u8, @splat('d')),
            .core_profile_id = "zts-model-1",
            .core_grammar_sha256 = &@as([64:0]u8, @splat('1')),
            .semantics_sha256 = &@as([64:0]u8, @splat('2')),
            .compiler_version = "test",
            .signed_at_unix = 7,
            .property_summary = long,
            .guarded_categories = "",
            .routes_count = 1,
        },
        .public_key = @as([std.crypto.sign.Ed25519.PublicKey.encoded_length]u8, @splat(0)),
        .fingerprint_hex = @splat('f'),
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer result.deinit();

    const out = try renderClaimsHuman(testing.allocator, "https://example.test", &result, false);
    defer testing.allocator.free(out);
    try testing.expect(out.len > 4096);
    try testing.expect(std.mem.find(u8, out, long) != null);
    try testing.expect(std.mem.endsWith(u8, out, "faultCovered=false\n"));
}

test "a pinned key is reported as pinned in human and JSON output" {
    const testing = std.testing;
    var result = envelope.VerifyResult{
        .claims = .{
            .contract_sha256 = &@as([64:0]u8, @splat('a')),
            .bytecode_sha256 = &@as([64:0]u8, @splat('b')),
            .policy_sha256 = &@as([64:0]u8, @splat('c')),
            .capability_hash = &@as([64:0]u8, @splat('d')),
            .core_profile_id = "zts-model-1",
            .core_grammar_sha256 = &@as([64:0]u8, @splat('1')),
            .semantics_sha256 = &@as([64:0]u8, @splat('2')),
            .compiler_version = "test",
            .signed_at_unix = 7,
            .property_summary = "pure",
            .guarded_categories = "",
            .routes_count = 1,
        },
        .public_key = @as([std.crypto.sign.Ed25519.PublicKey.encoded_length]u8, @splat(0)),
        .fingerprint_hex = @splat('f'),
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer result.deinit();

    const human = try renderClaimsHuman(testing.allocator, "https://example.test", &result, true);
    defer testing.allocator.free(human);
    try testing.expect(std.mem.startsWith(
        u8,
        human,
        "Signature verified: https://example.test\n" ++
            "  signed_at is the signer's own claim; no host is bound to this claim.\n",
    ));
    try testing.expect(std.mem.find(u8, human, "not pinned") == null);

    const json = try renderClaimsJson(testing.allocator, "https://example.test", &result, true);
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("keyPinned").?.bool);
}

const test_digest_header = "sha256=300a2664bcbaa90b9eaceffbb7e40f019a2cc9b050b7bc8d148d4cd7c28df5d9";

test "attestationFromDocument returns the JWS when the digest matches" {
    const jws = try attestationFromDocument(
        std.testing.allocator,
        test_digest_header,
        "{\"v\":\"zttp-attest-v5\",\"attest\":\"h.p.s\",\"contract\":{}}",
    );
    defer std.testing.allocator.free(jws);
    try std.testing.expectEqualStrings("h.p.s", jws);
}

test "attestationFromDocument refuses a digest that does not match the document" {
    try std.testing.expectError(error.AttestationDigestMismatch, attestationFromDocument(
        std.testing.allocator,
        test_digest_header,
        "{\"v\":\"zttp-attest-v5\",\"attest\":\"h.p.x\",\"contract\":{}}",
    ));
}

test "attestationFromDocument refuses a header that holds a JWS" {
    try std.testing.expectError(error.UnsupportedAttestationVersion, attestationFromDocument(
        std.testing.allocator,
        "h.p.s",
        "{\"v\":\"zttp-attest-v5\",\"attest\":\"h.p.s\",\"contract\":{}}",
    ));
}

test "attestationFromDocument refuses a document with another version" {
    try std.testing.expectError(error.UnsupportedAttestationVersion, attestationFromDocument(
        std.testing.allocator,
        test_digest_header,
        "{\"v\":\"zttp-attest-v4\",\"attest\":\"h.p.s\",\"contract\":{}}",
    ));
}

test "attestationFromDocument refuses a document that is not an attestation document" {
    try std.testing.expectError(error.MalformedAttestationDocument, attestationFromDocument(
        std.testing.allocator,
        test_digest_header,
        "{\"v\":\"zttp-attest-v5\"}",
    ));
}

test "the digest mismatch message names the response header" {
    try std.testing.expectEqualStrings(
        "verify: the attestation document does not match the response header\n",
        verificationFailureMessage(error.AttestationDigestMismatch) orelse return error.TestExpectedEqual,
    );
}

test "parseDurationSeconds accepts seconds and unit suffixes" {
    try std.testing.expectEqual(@as(u64, 0), try parseDurationSeconds("0"));
    try std.testing.expectEqual(@as(u64, 0), try parseDurationSeconds("0s"));
    try std.testing.expectEqual(@as(u64, 45), try parseDurationSeconds("45"));
    try std.testing.expectEqual(@as(u64, 45), try parseDurationSeconds("45s"));
    try std.testing.expectEqual(@as(u64, 45), try parseDurationSeconds("45S"));
    try std.testing.expectEqual(@as(u64, 900), try parseDurationSeconds("15m"));
    try std.testing.expectEqual(@as(u64, 900), try parseDurationSeconds("15M"));
    try std.testing.expectEqual(@as(u64, 7200), try parseDurationSeconds("2h"));
    try std.testing.expectEqual(@as(u64, 7200), try parseDurationSeconds("2H"));
    try std.testing.expectEqual(@as(u64, 604800), try parseDurationSeconds("7d"));
    try std.testing.expectEqual(@as(u64, 604800), try parseDurationSeconds("7D"));
}

test "parseDurationSeconds rejects malformed, negative, unknown-unit, and overflowing values" {
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds(""));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("-1"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("-10s"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("+10"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("abc"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("10ms"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("10w"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("1.5h"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("10 s"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("s"));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseDurationSeconds("99999999999999999999d"));
}

test "parseArgs: --max-build-age separate and equals forms" {
    const separate = try parseArgs(&.{
        "https://example.com/api",
        "--max-build-age",
        "3600",
    });
    try std.testing.expectEqual(@as(?u64, 3600), separate.max_build_age_seconds);

    const equals = try parseArgs(&.{
        "https://example.com/api",
        "--max-build-age=24h",
        "--json",
    });
    try std.testing.expectEqual(@as(?u64, 86400), equals.max_build_age_seconds);
    try std.testing.expect(equals.json_output);

    try std.testing.expectError(error.MissingArgument, parseArgs(&.{ "http://x", "--max-build-age" }));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseArgs(&.{ "http://x", "--max-build-age", "-5" }));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseArgs(&.{ "http://x", "--max-build-age=" }));
    try std.testing.expectError(error.InvalidMaxBuildAge, parseArgs(&.{ "http://x", "--max-build-age=bad" }));
}

test "checkBuildAge enforces exact boundaries and rejects missing or future timestamps" {
    try checkBuildAge(1_700_000_000, 1_700_000_000, 0);
    try checkBuildAge(1_700_000_000, 1_700_000_060, 60);
    try std.testing.expectError(error.BuildTooOld, checkBuildAge(1_700_000_000, 1_700_000_061, 60));
    try std.testing.expectError(error.BuildTooOld, checkBuildAge(1_700_000_000, 1_700_000_001, 0));
    try std.testing.expectError(error.MissingTimestamp, checkBuildAge(0, 1_700_000_000, 3600));
    try std.testing.expectError(error.MissingTimestamp, checkBuildAge(-1, 1_700_000_000, 3600));
    try std.testing.expectError(error.MissingTimestamp, checkBuildAge(std.math.minInt(i64), 1_700_000_000, 3600));
    try std.testing.expectError(error.FutureTimestamp, checkBuildAge(1_700_000_001, 1_700_000_000, 3600));
    try std.testing.expectError(error.FutureTimestamp, checkBuildAge(std.math.maxInt(i64), 1_700_000_000, 3600));
}

// ---------------------------------------------------------------------------
// Loopback HTTP end-to-end tests
// ---------------------------------------------------------------------------

const loopback_seed_a: [std.crypto.sign.Ed25519.KeyPair.seed_length]u8 = .{
    0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
    0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x01,
    0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
    0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0, 0x02,
};

const loopback_seed_b: [std.crypto.sign.Ed25519.KeyPair.seed_length]u8 = .{
    0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10,
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
    0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x11, 0x22,
    0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0x00,
};

const loopback_sample_contract = "{\"version\":14,\"routes\":[],\"properties\":{\"pure\":true}}";

const SignedFixture = struct {
    fingerprint_hex: [64]u8,
    jws_compact: []u8,
    digest_header: []u8,
    well_known_body: []u8,
    endpoint_response: []u8,
    well_known_response: []u8,

    fn build(
        allocator: std.mem.Allocator,
        seed: [std.crypto.sign.Ed25519.KeyPair.seed_length]u8,
        signed_at_unix: i64,
        property_summary: []const u8,
    ) !SignedFixture {
        var contract_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(loopback_sample_contract, &contract_digest, .{});
        const contract_hex = std.fmt.bytesToHex(contract_digest, .lower);

        const kp = try envelope.keyPairFromSeed(seed);
        const fingerprint_hex = envelope.keyFingerprint(kp.public_key.bytes);
        var env = try envelope.sign(allocator, .{
            .contract_sha256 = &contract_hex,
            .bytecode_sha256 = &@as([64:0]u8, @splat('b')),
            .policy_sha256 = &@as([64:0]u8, @splat('c')),
            .capability_hash = &@as([64:0]u8, @splat('d')),
            .runtime_policy_sha256 = &@as([64:0]u8, @splat('e')),
            .executable_root_sha256 = &@as([64:0]u8, @splat('f')),
            .core_profile_id = "zts-model-1",
            .core_grammar_sha256 = &@as([64:0]u8, @splat('1')),
            .semantics_sha256 = &@as([64:0]u8, @splat('2')),
            .compiler_version = "0.26.0-test",
            .signed_at_unix = signed_at_unix,
            .property_summary = property_summary,
            .guarded_categories = "env",
            .routes_count = 2,
        }, kp);
        errdefer env.deinit(allocator);
        const jws_compact = env.intoJws();
        errdefer allocator.free(jws_compact);

        const digest_header = try attest_header_strings.attestDigest(allocator, jws_compact);
        errdefer allocator.free(digest_header);

        var doc = try well_known.build(allocator, loopback_sample_contract, jws_compact, kp.public_key.bytes, &contract_hex);
        errdefer doc.deinit(allocator);
        const well_known_body = try allocator.dupe(u8, doc.body);
        doc.deinit(allocator);
        errdefer allocator.free(well_known_body);

        const endpoint_response = try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/plain\r\n" ++
                "Content-Length: 2\r\n" ++
                "Connection: close\r\n" ++
                "{s}: {s}\r\n" ++
                "\r\n" ++
                "ok",
            .{ attest_header_strings.header_name_attest, digest_header },
        );
        errdefer allocator.free(endpoint_response);

        const well_known_response = try std.fmt.allocPrint(
            allocator,
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n" ++
                "\r\n" ++
                "{s}",
            .{ well_known_body.len, well_known_body },
        );
        errdefer allocator.free(well_known_response);

        return .{
            .fingerprint_hex = fingerprint_hex,
            .jws_compact = jws_compact,
            .digest_header = digest_header,
            .well_known_body = well_known_body,
            .endpoint_response = endpoint_response,
            .well_known_response = well_known_response,
        };
    }

    fn deinit(self: *SignedFixture, allocator: std.mem.Allocator) void {
        allocator.free(self.well_known_response);
        allocator.free(self.endpoint_response);
        allocator.free(self.well_known_body);
        allocator.free(self.digest_header);
        allocator.free(self.jws_compact);
    }
};

const LoopbackVerifyServer = struct {
    io_backend: std.Io.Threaded,
    listener: std.Io.net.Server,
    port: u16,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    requests_served: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    endpoint_response: []const u8,
    well_known_response: []const u8,
    close_immediately: bool = false,
    /// Read the request and send nothing until `deinit`.
    stall: bool = false,

    const Config = struct {
        endpoint_response: []const u8 = "",
        well_known_response: []const u8 = "",
        close_immediately: bool = false,
        stall: bool = false,
    };

    fn init(allocator: std.mem.Allocator, cfg: Config) !LoopbackVerifyServer {
        var io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty });
        errdefer io_backend.deinit();
        const io = io_backend.io();
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const listener = try address.listen(io, .{ .reuse_address = true });
        return .{
            .io_backend = io_backend,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .endpoint_response = cfg.endpoint_response,
            .well_known_response = cfg.well_known_response,
            .close_immediately = cfg.close_immediately,
            .stall = cfg.stall,
        };
    }

    fn start(self: *LoopbackVerifyServer) !void {
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    fn url(self: *const LoopbackVerifyServer, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    fn deinit(self: *LoopbackVerifyServer) void {
        self.stopping.store(true, .release);
        const io = self.io_backend.io();
        if (self.thread) |thread| {
            // Wake the blocking accept() call with a loopback connection so
            // thread.join() always terminates immediately.
            if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
                if (addr.connect(io, .{ .mode = .stream })) |wake| {
                    var wake_stream = wake;
                    wake_stream.close(io);
                } else |_| {}
            } else |_| {}
            thread.join();
            self.thread = null;
        }
        self.listener.deinit(io);
        self.io_backend.deinit();
    }

    fn serveLoop(self: *LoopbackVerifyServer) void {
        const io = self.io_backend.io();
        while (!self.stopping.load(.acquire)) {
            var stream = self.listener.accept(io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                else => return,
            };
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;

            _ = self.requests_served.fetchAdd(1, .acq_rel);
            if (self.close_immediately) continue;

            const target = readRequestTarget(&stream, io) orelse continue;
            if (self.stall) {
                while (!self.stopping.load(.acquire)) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
                return;
            }
            const response = if (std.mem.eql(u8, target, well_known.route_path))
                self.well_known_response
            else
                self.endpoint_response;

            var write_buf: [4096]u8 = undefined;
            var writer = stream.writer(io, &write_buf);
            writer.interface.writeAll(response) catch continue;
            writer.interface.flush() catch continue;
        }
    }

    fn readRequestTarget(stream: *std.Io.net.Stream, io: std.Io) ?[]const u8 {
        // Static-sized per-thread buffer would race across tests if shared;
        // return a well-known constant slice or empty sentinel after parsing.
        var buf: [4096]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len) {
            var vecs: [1][]u8 = .{buf[len..]};
            const read = stream.readWithControl(io, &vecs, &.{}) catch return null;
            if (read.data_len == 0) break;
            len += read.data_len;
            if (std.mem.find(u8, buf[0..len], "\r\n\r\n") != null) break;
        }
        const raw = buf[0..len];
        const line_end = std.mem.find(u8, raw, "\r\n") orelse return null;
        const line = raw[0..line_end];
        const first_space = std.mem.findScalar(u8, line, ' ') orelse return null;
        const rest = line[first_space + 1 ..];
        const second_space = std.mem.findScalar(u8, rest, ' ') orelse return null;
        const target = rest[0..second_space];
        if (std.mem.eql(u8, target, well_known.route_path)) return well_known.route_path;
        return "/";
    }
};

test "loopback: verify_cli.run returns exit 0 on valid signed endpoint (unpinned and pinned)" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure, read_only");
    defer fx.deinit(testing.allocator);

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = fx.endpoint_response,
        .well_known_response = fx.well_known_response,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    // Unpinned JSON mode
    var stdout_json: std.ArrayList(u8) = .empty;
    defer stdout_json.deinit(testing.allocator);
    var stderr_json: std.ArrayList(u8) = .empty;
    defer stderr_json.deinit(testing.allocator);

    const code_unpinned = try runCaptured(testing.allocator, .{
        .url = target_url,
        .json_output = true,
    }, &stdout_json, &stderr_json);
    try testing.expectEqual(exit_ok, code_unpinned);
    try testing.expectEqualStrings("", stderr_json.items);
    try testing.expectEqual(@as(usize, 2), server.requests_served.load(.acquire));

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, stdout_json.items, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const url_field = obj.get("url") orelse return error.TestUnexpectedResult;
    const fp_field = obj.get("keyFingerprint") orelse return error.TestUnexpectedResult;
    const pinned_field = obj.get("keyPinned") orelse return error.TestUnexpectedResult;
    const assurance_field = obj.get("assurance") orelse return error.TestUnexpectedResult;
    const signed_at_field = obj.get("signedAt") orelse return error.TestUnexpectedResult;
    const summary_field = obj.get("propertySummary") orelse return error.TestUnexpectedResult;
    const routes_field = obj.get("routesCount") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(target_url, url_field.string);
    try testing.expectEqualStrings(&fx.fingerprint_hex, fp_field.string);
    try testing.expect(!pinned_field.bool);
    try testing.expectEqualStrings("provenance_only", assurance_field.string);
    try testing.expectEqual(@as(i64, 1_700_000_000), signed_at_field.integer);
    try testing.expectEqualStrings("pure, read_only", summary_field.string);
    try testing.expectEqual(@as(i64, 2), routes_field.integer);

    // Pinned human mode with uppercase --trust-key copy (case-insensitive hex match)
    var upper_fp: [64]u8 = undefined;
    for (fx.fingerprint_hex, 0..) |c, idx| {
        upper_fp[idx] = std.ascii.toUpper(c);
    }
    var stdout_pinned: std.ArrayList(u8) = .empty;
    defer stdout_pinned.deinit(testing.allocator);
    var stderr_pinned: std.ArrayList(u8) = .empty;
    defer stderr_pinned.deinit(testing.allocator);

    const code_pinned = try runCaptured(testing.allocator, .{
        .url = target_url,
        .trust_key_fingerprint_hex = &upper_fp,
        .json_output = false,
    }, &stdout_pinned, &stderr_pinned);
    try testing.expectEqual(exit_ok, code_pinned);
    try testing.expectEqualStrings("", stderr_pinned.items);
    const expected_prefix = try std.fmt.allocPrint(testing.allocator, "Signature verified: {s}\n", .{target_url});
    defer testing.allocator.free(expected_prefix);
    try testing.expect(std.mem.startsWith(u8, stdout_pinned.items, expected_prefix));
    try testing.expect(std.mem.find(u8, stdout_pinned.items, "not pinned") == null);
    try testing.expect(std.mem.find(u8, stdout_pinned.items, "claimed chips:    pure, read_only\n") != null);
}

test "loopback: verify_cli.run public entry point succeeds with empty chips" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "");
    defer fx.deinit(testing.allocator);

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = fx.endpoint_response,
        .well_known_response = fx.well_known_response,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/");
    defer testing.allocator.free(target_url);

    // Verify captured output has "(none)" for empty chips.
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);
    const captured_code = try runCaptured(testing.allocator, .{
        .url = target_url,
        .trust_key_fingerprint_hex = &fx.fingerprint_hex,
    }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_ok, captured_code);
    try testing.expectEqualStrings("", stderr_buf.items);
    try testing.expect(std.mem.find(u8, stdout_buf.items, "claimed chips:    (none)\n") != null);

    // Exercise the public `run()` wrapper itself end-to-end over loopback.
    const public_code = try run(testing.allocator, .{
        .url = target_url,
        .trust_key_fingerprint_hex = &fx.fingerprint_hex,
        .max_build_age_seconds = 60,
        .now_unix = 1_700_000_060,
        .json_output = true,
    });
    try testing.expectEqual(exit_ok, public_code);
    try testing.expectEqual(@as(usize, 4), server.requests_served.load(.acquire));
}

test "loopback: unsupported URL scheme returns exit 1" {
    const testing = std.testing;
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{
        .url = "ftp://127.0.0.1:8080/api",
    }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_arg_error, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    try testing.expectEqualStrings("verify: only http and https URLs are supported\n", stderr_buf.items);
}

test "loopback: endpoint without Zttp-Attest header returns exit 2" {
    const testing = std.testing;
    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
        .well_known_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/health");
    defer testing.allocator.free(target_url);

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_not_attested, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    try testing.expectEqualStrings("verify: endpoint did not return Zttp-Attest header\n", stderr_buf.items);
    try testing.expectEqual(@as(usize, 1), server.requests_served.load(.acquire));
}

test "loopback: digest mismatch between header and well-known document returns exit 3" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure");
    defer fx.deinit(testing.allocator);

    const wrong_header_resp = "HTTP/1.1 200 OK\r\n" ++
        "Content-Length: 2\r\n" ++
        "Connection: close\r\n" ++
        "Zttp-Attest: sha256=" ++ &@as([64:0]u8, @splat('0')) ++ "\r\n" ++
        "\r\n" ++
        "ok";

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = wrong_header_resp,
        .well_known_response = fx.well_known_response,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_signature_invalid, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    try testing.expectEqualStrings(
        "verify: the attestation document does not match the response header\n",
        stderr_buf.items,
    );
    try testing.expectEqual(@as(usize, 2), server.requests_served.load(.acquire));
}

test "loopback: tampered JWS payload with matching digest returns exit 3" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure");
    defer fx.deinit(testing.allocator);

    // Flip one character in the JWS payload segment so the SHA-256 header digest
    // still matches the well-known document, forcing envelope.verify to reject
    // the Ed25519 signature.
    const tampered_jws = try testing.allocator.dupe(u8, fx.jws_compact);
    defer testing.allocator.free(tampered_jws);
    const first_dot = std.mem.findScalar(u8, tampered_jws, '.') orelse return error.TestUnexpectedResult;
    const flip_idx = first_dot + 5;
    tampered_jws[flip_idx] = if (tampered_jws[flip_idx] == 'A') 'B' else 'A';

    const tampered_digest = try attest_header_strings.attestDigest(testing.allocator, tampered_jws);
    defer testing.allocator.free(tampered_digest);

    const endpoint_resp = try std.fmt.allocPrint(
        testing.allocator,
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\nZttp-Attest: {s}\r\n\r\nok",
        .{tampered_digest},
    );
    defer testing.allocator.free(endpoint_resp);

    const well_known_body = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"v\":\"{s}\",\"attest\":\"{s}\",\"contract\":{{}}}}",
        .{ envelope.version_tag, tampered_jws },
    );
    defer testing.allocator.free(well_known_body);

    const well_known_resp = try std.fmt.allocPrint(
        testing.allocator,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ well_known_body.len, well_known_body },
    );
    defer testing.allocator.free(well_known_resp);

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = endpoint_resp,
        .well_known_response = well_known_resp,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_signature_invalid, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    try testing.expectEqualStrings(
        "verify: signature verification failed: SignatureMismatch\n",
        stderr_buf.items,
    );
    try testing.expectEqual(@as(usize, 2), server.requests_served.load(.acquire));
}

test "loopback: legacy JWS header, malformed document, and unsupported version return exit 3" {
    const testing = std.testing;

    // 1. Legacy header (JWS without sha256= prefix) refused before fetching well-known.
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\nZttp-Attest: h.p.s\r\n\r\nok",
            .well_known_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_signature_invalid, code);
        try testing.expectEqualStrings(
            "verify: attestation format is not supported; rebuild the artifact with this zttp version\n",
            stderr_buf.items,
        );
        try testing.expectEqual(@as(usize, 1), server.requests_served.load(.acquire));
    }

    // 2. Malformed well-known JSON document.
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\nZttp-Attest: " ++ test_digest_header ++ "\r\n\r\nok",
            .well_known_response = "HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nnot-json",
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_signature_invalid, code);
        try testing.expectEqualStrings("verify: the attestation document is malformed\n", stderr_buf.items);
    }

    // 3. Predecessor well-known version (zttp-attest-v4).
    {
        const v4_doc = "{\"v\":\"zttp-attest-v4\",\"attest\":\"h.p.s\",\"contract\":{}}";
        const well_known_resp = try std.fmt.allocPrint(
            testing.allocator,
            "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ v4_doc.len, v4_doc },
        );
        defer testing.allocator.free(well_known_resp);

        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\nZttp-Attest: " ++ test_digest_header ++ "\r\n\r\nok",
            .well_known_response = well_known_resp,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_signature_invalid, code);
        try testing.expectEqualStrings(
            "verify: attestation format is not supported; rebuild the artifact with this zttp version\n",
            stderr_buf.items,
        );
    }
}

test "loopback: --trust-key mismatch returns exit 4 with expected and actual fingerprints" {
    const testing = std.testing;
    var fx_a = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure");
    defer fx_a.deinit(testing.allocator);

    const kp_b = try envelope.keyPairFromSeed(loopback_seed_b);
    const wrong_fp = envelope.keyFingerprint(kp_b.public_key.bytes);

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = fx_a.endpoint_response,
        .well_known_response = fx_a.well_known_response,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{
        .url = target_url,
        .trust_key_fingerprint_hex = &wrong_fp,
    }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_key_mismatch, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    const expected_err = try std.fmt.allocPrint(
        testing.allocator,
        "verify: key fingerprint does not match --trust-key\n  expected: {s}\n  actual:   {s}\n",
        .{ wrong_fp, fx_a.fingerprint_hex },
    );
    defer testing.allocator.free(expected_err);
    try testing.expectEqualStrings(expected_err, stderr_buf.items);
}

test "loopback: HTTP status errors, unhandled redirects, and transport failures return exit 5" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure");
    defer fx.deinit(testing.allocator);

    // 1. Endpoint returns 500 Internal Server Error.
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            .well_known_response = fx.well_known_response,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_http_error, code);
        try testing.expectEqualStrings("verify: HTTP request returned non-2xx status\n", stderr_buf.items);
        try testing.expectEqual(@as(usize, 1), server.requests_served.load(.acquire));
    }

    // 2. Endpoint returns 302 redirect (verifier refuses redirects).
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = "HTTP/1.1 302 Found\r\nLocation: /other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            .well_known_response = fx.well_known_response,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_http_error, code);
        try testing.expectEqualStrings("verify: HTTP request returned non-2xx status\n", stderr_buf.items);
        try testing.expectEqual(@as(usize, 1), server.requests_served.load(.acquire));
    }

    // 3. Endpoint succeeds with Zttp-Attest, but /.well-known/zttp-attest returns 404.
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = fx.endpoint_response,
            .well_known_response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_http_error, code);
        try testing.expectEqualStrings("verify: HTTP request returned non-2xx status\n", stderr_buf.items);
        try testing.expectEqual(@as(usize, 2), server.requests_served.load(.acquire));
    }

    // 4. Server closes socket immediately without returning an HTTP response.
    {
        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .close_immediately = true,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_http_error, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expect(std.mem.startsWith(u8, stderr_buf.items, "verify: request failed: "));
    }

    // 5. Connection refused on a closed loopback port.
    {
        var io_backend = std.Io.Threaded.init(testing.allocator, .{ .environ = .empty });
        defer io_backend.deinit();
        const io = io_backend.io();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var temp_listener = try addr.listen(io, .{ .reuse_address = true });
        const closed_port = temp_listener.socket.address.getPort();
        temp_listener.deinit(io);

        const target_url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}/api", .{closed_port});
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{ .url = target_url }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_http_error, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expect(std.mem.startsWith(u8, stderr_buf.items, "verify: request failed: "));
    }
}

test "loopback: --max-build-age accepts fresh attestation and refuses stale attestation" {
    const testing = std.testing;
    var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1_700_000_000, "pure");
    defer fx.deinit(testing.allocator);

    var server = try LoopbackVerifyServer.init(testing.allocator, .{
        .endpoint_response = fx.endpoint_response,
        .well_known_response = fx.well_known_response,
    });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    // Exact boundary (age == max_build_age_seconds) succeeds.
    {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 300,
            .now_unix = 1_700_000_300,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_ok, code);
        try testing.expectEqualStrings("", stderr_buf.items);
    }

    // One second past boundary fails with exit 6 and clear stderr message.
    {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 300,
            .now_unix = 1_700_000_301,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expectEqualStrings(
            "verify: attestation build age (301s) exceeds --max-build-age (300s)\n",
            stderr_buf.items,
        );
    }

    // --max-build-age 0: exact timestamp passes, 1s older fails.
    {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const ok_code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 0,
            .now_unix = 1_700_000_000,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_ok, ok_code);

        stdout_buf.clearRetainingCapacity();
        stderr_buf.clearRetainingCapacity();
        const stale_code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 0,
            .now_unix = 1_700_000_001,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, stale_code);
        try testing.expectEqualStrings(
            "verify: attestation build age (1s) exceeds --max-build-age (0s)\n",
            stderr_buf.items,
        );
    }

    // Future signedAt is refused with exit 6 when --max-build-age is set.
    {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 3600,
            .now_unix = 1_699_999_990,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expectEqualStrings(
            "verify: attestation signedAt timestamp (1700000000) is in the future (now: 1699999990)\n",
            stderr_buf.items,
        );
    }

    // Key mismatch still takes precedence over build age failure.
    {
        const kp_b = try envelope.keyPairFromSeed(loopback_seed_b);
        const wrong_fp = envelope.keyFingerprint(kp_b.public_key.bytes);
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .trust_key_fingerprint_hex = &wrong_fp,
            .max_build_age_seconds = 60,
            .now_unix = 1_700_009_000,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_key_mismatch, code);
    }

    // Without --max-build-age, an arbitrarily old build still exits 0.
    {
        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .now_unix = 1_900_000_000,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_ok, code);
        try testing.expectEqualStrings("", stderr_buf.items);
    }

    // Default wall clock (now_unix == null) rejects an epoch-era build.
    {
        var old_fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 1, "pure");
        defer old_fx.deinit(testing.allocator);

        var old_server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = old_fx.endpoint_response,
            .well_known_response = old_fx.well_known_response,
        });
        defer old_server.deinit();
        try old_server.start();

        const old_url = try old_server.url(testing.allocator, "/api");
        defer testing.allocator.free(old_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = old_url,
            .max_build_age_seconds = 3600,
            .now_unix = null,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expect(std.mem.startsWith(u8, stderr_buf.items, "verify: attestation build age ("));
        try testing.expect(std.mem.endsWith(u8, stderr_buf.items, "s) exceeds --max-build-age (3600s)\n"));
    }
}

test "loopback: --max-build-age refuses missing (0) or negative signedAt timestamps" {
    const testing = std.testing;

    // 1. signedAt = 0 (missing / unset sentinel)
    {
        var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, 0, "pure");
        defer fx.deinit(testing.allocator);

        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = fx.endpoint_response,
            .well_known_response = fx.well_known_response,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 3600,
            .now_unix = 1_700_000_000,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expectEqualStrings(
            "verify: attestation has no valid signedAt timestamp (got 0)\n",
            stderr_buf.items,
        );

        // Without --max-build-age, signedAt = 0 remains accepted.
        stdout_buf.clearRetainingCapacity();
        stderr_buf.clearRetainingCapacity();
        const unrestricted_code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .json_output = true,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_ok, unrestricted_code);
    }

    // 2. signedAt = -5 (negative timestamp)
    {
        var fx = try SignedFixture.build(testing.allocator, loopback_seed_a, -5, "pure");
        defer fx.deinit(testing.allocator);

        var server = try LoopbackVerifyServer.init(testing.allocator, .{
            .endpoint_response = fx.endpoint_response,
            .well_known_response = fx.well_known_response,
        });
        defer server.deinit();
        try server.start();

        const target_url = try server.url(testing.allocator, "/api");
        defer testing.allocator.free(target_url);

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(testing.allocator);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);

        const code = try runCaptured(testing.allocator, .{
            .url = target_url,
            .max_build_age_seconds = 3600,
            .now_unix = 1_700_000_000,
        }, &stdout_buf, &stderr_buf);
        try testing.expectEqual(exit_build_too_old, code);
        try testing.expectEqualStrings("", stdout_buf.items);
        try testing.expectEqualStrings(
            "verify: attestation has no valid signedAt timestamp (got -5)\n",
            stderr_buf.items,
        );
    }
}

test "loopback: a server that never answers ends verify with a timeout" {
    const testing = std.testing;
    var server = try LoopbackVerifyServer.init(testing.allocator, .{ .stall = true });
    defer server.deinit();
    try server.start();

    const target_url = try server.url(testing.allocator, "/api");
    defer testing.allocator.free(target_url);

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(testing.allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(testing.allocator);

    const code = try runCaptured(testing.allocator, .{
        .url = target_url,
        .fetch_timeout_ms = 200,
    }, &stdout_buf, &stderr_buf);
    try testing.expectEqual(exit_http_error, code);
    try testing.expectEqualStrings("", stdout_buf.items);
    try testing.expectEqualStrings("verify: request timed out after 200 ms\n", stderr_buf.items);
    try testing.expectEqual(@as(usize, 1), server.requests_served.load(.acquire));
}

test "a connect that passes the deadline reports the same timeout as a stalled exchange" {
    // `OutboundIo` fails a connect past the deadline with `error.Timeout`,
    // before the watchdog exists. A stalled exchange fails with `error.TimedOut`.
    // A loopback listener cannot make a connect hang on every host, so this
    // test starts at the function that maps the error to the report.
    const testing = std.testing;
    const errors = [_]anyerror{ error.Timeout, error.TimedOut };
    for (errors) |err| {
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(testing.allocator);
        const sink = OutputSink{ .allocator = testing.allocator, .stderr_buf = &stderr_buf };
        try testing.expectEqual(exit_http_error, reportFetchError(&sink, err, 200));
        try testing.expectEqualStrings("verify: request timed out after 200 ms\n", stderr_buf.items);
    }
}
