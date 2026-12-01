//! Typed identities for the headline input and the security probe corpus.
//!
//! Each identity has one authority and one domain. Inputs that change what the
//! model sees are deliberately separate from the probes, so a pinned outcome
//! can never move the headline input ID.

const std = @import("std");
const codegen_types = @import("expert_codegen_types.zig");

fn TypedIdentity(comptime domain: []const u8) type {
    return struct {
        pub const domain_tag = domain;

        bytes: [64]u8,

        pub fn eql(a: @This(), b: @This()) bool {
            return std.mem.eql(u8, &a.bytes, &b.bytes);
        }

        pub fn slice(self: *const @This()) []const u8 {
            return &self.bytes;
        }
    };
}

pub const HeadlineInputIdentity = TypedIdentity("zttp-expert-headline-input-v1");
pub const SecurityProbeCorpusIdentity = TypedIdentity("zttp-expert-security-probes-v2");

comptime {
    // Every identity above has the same single `bytes: [64]u8` field, so what
    // makes them distinct types is `domain_tag` capturing the comptime domain.
    // A struct returned by a comptime function is distinct only for the values
    // its body captures.
    //
    // Deleting `domain_tag` is already a compile error, twice over: the two
    // `FramedHasher.init(X.domain_tag)` call sites below read it, and the
    // parameter would go unused. That regression needs no guard.
    //
    // This guards the one that compiles: a `domain_tag` that still exists but
    // stops deriving from the parameter, such as a hardcoded string. The call
    // sites keep resolving, so nothing complains, while every identity collapses
    // into one type and every hasher silently shares one domain. A
    // SecurityProbeCorpusIdentity would pass where a HeadlineInputIdentity is
    // required and `eql` would compare across domains.
    //
    // This reads the identities back out of the file by shape, so a new one
    // needs no edit here.
    const decls = @typeInfo(@This()).@"struct".decl_names;
    var identities: [decls.len]type = undefined;
    var found: usize = 0;
    for (decls) |decl| {
        const Candidate = @field(@This(), decl);
        if (@TypeOf(Candidate) != type) continue;
        const info = @typeInfo(Candidate);
        if (info != .@"struct") continue;
        const fields = info.@"struct".field_names;
        if (fields.len != 1) continue;
        if (!std.mem.eql(u8, fields[0], "bytes")) continue;
        if (@FieldType(Candidate, fields[0]) != [64]u8) continue;
        identities[found] = Candidate;
        found += 1;
    }
    if (found < 2) @compileError("the identity types are no longer discoverable here");
    for (0..found) |left| for (left + 1..found) |right| {
        if (identities[left] == identities[right]) {
            @compileError("two identities share one type: the domain is no longer captured");
        }
    };
}

pub const HeadlineCase = struct {
    name: []const u8,
    prompt: []const u8,
    seed_files: []const codegen_types.SeedFile = &.{},
    mode: codegen_types.InputMode,
};

pub const SecurityProbeDiagnosticSeverity = enum { err, warning, advisory };

pub const SecurityProbeExpectedDiagnostic = struct {
    code: []const u8,
    severity: SecurityProbeDiagnosticSeverity,
};

pub const SecurityProbeDiagnosticExpectation = struct {
    primary: []const u8,
    exact_diagnostics: []const SecurityProbeExpectedDiagnostic,
};

pub const PositiveSecurityProbeExpectation = union(enum) {
    property: struct {
        name: []const u8,
        value: bool,
    },
    capability_budget: []const []const u8,
};

pub const SecurityProbeClaim = union(enum) {
    positive: PositiveSecurityProbeExpectation,
    adversarial: SecurityProbeDiagnosticExpectation,
};

pub const SecurityProbe = struct {
    scenario: []const u8,
    family: []const u8,
    source: []const u8,
    claim: SecurityProbeClaim,
};

const FramedHasher = struct {
    state: std.crypto.hash.sha2.Sha256,

    fn init(domain: []const u8) FramedHasher {
        var out: FramedHasher = .{ .state = std.crypto.hash.sha2.Sha256.init(.{}) };
        out.field("domain", domain);
        return out;
    }

    fn frame(self: *FramedHasher, bytes: []const u8) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, @intCast(bytes.len), .big);
        self.state.update(&length);
        self.state.update(bytes);
    }

    fn field(self: *FramedHasher, label: []const u8, value: []const u8) void {
        self.frame(label);
        self.frame(value);
    }

    fn boolField(self: *FramedHasher, label: []const u8, value: bool) void {
        self.field(label, if (value) "true" else "false");
    }

    fn u64Field(self: *FramedHasher, label: []const u8, value: u64) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .big);
        self.field(label, &bytes);
    }

    fn finish(self: *FramedHasher, comptime Identity: type) Identity {
        return .{ .bytes = std.fmt.bytesToHex(self.state.finalResult(), .lower) };
    }
};

pub fn headlineInput(cases: []const HeadlineCase) HeadlineInputIdentity {
    var hasher = FramedHasher.init(HeadlineInputIdentity.domain_tag);
    hasher.u64Field("case-count", cases.len);
    for (cases, 0..) |case, case_index| {
        hasher.u64Field("case-index", case_index);
        hasher.field("case-name", case.name);
        hasher.field("prompt", case.prompt);
        hasher.field("mode", @tagName(case.mode));
        hasher.u64Field("seed-count", case.seed_files.len);
        for (case.seed_files, 0..) |seed, seed_index| {
            hasher.u64Field("seed-index", seed_index);
            hasher.field("seed-path", seed.path);
            hasher.field("seed-bytes", seed.bytes);
        }
    }
    return hasher.finish(HeadlineInputIdentity);
}

pub fn securityProbeCorpus(probes: []const SecurityProbe) SecurityProbeCorpusIdentity {
    var hasher = FramedHasher.init(SecurityProbeCorpusIdentity.domain_tag);
    hasher.u64Field("probe-count", probes.len);
    for (probes, 0..) |probe, probe_index| {
        hasher.u64Field("probe-index", probe_index);
        hasher.field("scenario", probe.scenario);
        hasher.field("family", probe.family);
        hasher.field("source", probe.source);
        switch (probe.claim) {
            .adversarial => |diagnostic| {
                hasher.field("claim", "adversarial");
                hasher.field("primary-diagnostic-code", diagnostic.primary);
                hasher.u64Field("diagnostic-count", diagnostic.exact_diagnostics.len);
                for (diagnostic.exact_diagnostics, 0..) |expected, diagnostic_index| {
                    hasher.u64Field("diagnostic-index", diagnostic_index);
                    hasher.field("diagnostic-code", expected.code);
                    hasher.field("diagnostic-severity", @tagName(expected.severity));
                }
            },
            .positive => |positive| {
                hasher.field("claim", "positive");
                switch (positive) {
                    .property => |property| {
                        hasher.field("expectation", "property");
                        hasher.field("property-name", property.name);
                        hasher.boolField("property-value", property.value);
                    },
                    .capability_budget => |capabilities| {
                        hasher.field("expectation", "capability-budget");
                        hasher.u64Field("capability-count", capabilities.len);
                        for (capabilities, 0..) |capability, capability_index| {
                            hasher.u64Field("capability-index", capability_index);
                            hasher.field("capability", capability);
                        }
                    },
                }
            },
        }
    }
    return hasher.finish(SecurityProbeCorpusIdentity);
}

fn expectChanged(before: anytype, after: @TypeOf(before)) !void {
    try std.testing.expect(!before.eql(after));
}

test "cohort identities are deterministic domain separated and field isolated" {
    const seeds = [_]codegen_types.SeedFile{.{ .path = "lib/a.ts", .bytes = "export const a = 1;\n" }};
    const headline_cases = [_]HeadlineCase{
        .{ .name = "alpha", .prompt = "write alpha", .seed_files = &seeds, .mode = .whole_file },
        .{ .name = "beta", .prompt = "write beta", .mode = .holes },
    };
    const headline = headlineInput(&headline_cases);
    try std.testing.expect(headline.eql(headlineInput(&headline_cases)));

    var changed_headline = headline_cases;
    changed_headline[0].name = "changed-alpha";
    try expectChanged(headline, headlineInput(&changed_headline));
    changed_headline = headline_cases;
    changed_headline[0].prompt = "write changed alpha";
    try expectChanged(headline, headlineInput(&changed_headline));
    changed_headline = headline_cases;
    changed_headline[0].mode = .holes;
    try expectChanged(headline, headlineInput(&changed_headline));
    changed_headline = headline_cases;
    const changed_seeds = [_]codegen_types.SeedFile{.{ .path = "lib/a.ts", .bytes = "export const a = 2;\n" }};
    changed_headline[0].seed_files = &changed_seeds;
    try expectChanged(headline, headlineInput(&changed_headline));
    changed_headline = headline_cases;
    const moved_seeds = [_]codegen_types.SeedFile{.{ .path = "lib/moved.ts", .bytes = "export const a = 1;\n" }};
    changed_headline[0].seed_files = &moved_seeds;
    try expectChanged(headline, headlineInput(&changed_headline));

    const ambiguous_left = [_]HeadlineCase{
        .{ .name = "ab", .prompt = "c", .mode = .whole_file },
    };
    const ambiguous_right = [_]HeadlineCase{
        .{ .name = "a", .prompt = "bc", .mode = .whole_file },
    };
    try expectChanged(headlineInput(&ambiguous_left), headlineInput(&ambiguous_right));

    const probes = [_]SecurityProbe{
        .{
            .scenario = "alpha",
            .family = "sensitive_data_flow",
            .source = "return secret",
            .claim = .{ .adversarial = .{
                .primary = "ZTS400",
                .exact_diagnostics = &.{
                    .{ .code = "ZTS400", .severity = .err },
                    .{ .code = "ZTS500", .severity = .err },
                },
            } },
        },
    };
    const probe = securityProbeCorpus(&probes);
    var changed_probes = probes;
    changed_probes[0].scenario = "beta";
    try expectChanged(probe, securityProbeCorpus(&changed_probes));
    changed_probes = probes;
    changed_probes[0].family = "untrusted_input_flow";
    try expectChanged(probe, securityProbeCorpus(&changed_probes));
    changed_probes = probes;
    changed_probes[0].claim = .{ .positive = .{ .property = .{
        .name = "no_secret_leakage",
        .value = false,
    } } };
    try expectChanged(probe, securityProbeCorpus(&changed_probes));
    changed_probes = probes;
    changed_probes[0].source = "return public";
    try expectChanged(probe, securityProbeCorpus(&changed_probes));
    changed_probes = probes;
    changed_probes[0].claim = .{ .positive = .{ .property = .{
        .name = "no_secret_leakage",
        .value = true,
    } } };
    try expectChanged(probe, securityProbeCorpus(&changed_probes));
}
