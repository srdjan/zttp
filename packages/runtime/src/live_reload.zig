//! Proven Live Reload
//!
//! Watches handler source files and hot-swaps the running handler when changes
//! are detected. With --prove, diffs the behavioral contract against the
//! running version and only applies changes proven safe by the upgrade verifier.
//!
//! Data flow on file change:
//!   1. Read handler source, run full analysis pipeline (runCheckOnlyWithOptions)
//!   2. If analysis fails: print errors, keep running old handler
//!   3. Diff new contract against current contract (if --prove)
//!   4. If safe or safe_with_additions: hot-swap pool, update server contract
//!   5. If breaking: print diff, keep old handler, suggest --force-swap

const std = @import("std");
const Server = @import("server.zig").Server;
const shared = @import("cli_shared.zig");
const contract_runtime = @import("contract_runtime.zig");
const zts = @import("zts");
const project_config = @import("project_config");
const compat = zts.compat;
const zts_cli = @import("zts_cli");
const precompile = zts_cli.precompile;
const check_context = zts_cli.check_context;
const contract_diff = zts.contract_diff;
const upgrade_verifier = zts_cli.upgrade_verifier;
const HandlerContract = zts.HandlerContract;
const HandlerPolicy = zts.HandlerPolicy;
const CheckedServe = @import("serve_policy_types.zig").CheckedServe;
const checked_source = @import("checked_source.zig");
const ImportSet = checked_source.ImportSet;
const CaptureReader = checked_source.CaptureReader;
const serve_policy = @import("serve_policy.zig");
const deploy_manifest = zts_cli.deploy_manifest;
const review_facts_mod = @import("proofs/review.zig");
const spec_diagnostic = @import("proofs/spec_diagnostic.zig");
const proof_ledger = @import("proof_ledger.zig");
const proof_card_tui = @import("proof_card_tui.zig");
const printer_mod = @import("proofs/printer.zig");
const counterexample_pipeline = @import("counterexample_pipeline.zig");
const json_diag = precompile.json_diag;

/// A single ZTS diagnostic carried through analysis for terminal display.
/// All slices are owned by the producer so the diagnostic stays valid past
/// the transient `CheckResult` lifetime upstream.
pub const Diagnostic = struct {
    code: []u8,
    severity: []u8,
    file: []u8,
    line: u32,
    column: u32,
    message: []u8,
    suggestion: ?[]u8,

    pub fn deinit(self: *Diagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        allocator.free(self.severity);
        allocator.free(self.file);
        allocator.free(self.message);
        if (self.suggestion) |s| allocator.free(s);
        self.* = undefined;
    }
};

pub const LiveReloadConfig = struct {
    /// Enable contract diffing (--prove)
    prove: bool = false,
    /// Allow breaking changes to be applied (--force-swap)
    force_swap: bool = false,
    /// Polling interval in milliseconds
    poll_interval_ms: i64 = 250,
    /// Project discovery start. Null starts at the working directory.
    project_start: ?[]const u8 = null,
    /// The schema path of the running server. Reload keeps using this database.
    sql_schema_path: ?[]const u8 = null,
};

/// What the start check of `serve --watch` accepted. The watcher installs it as
/// the initial proof and does not read or check the entry again, so the pool
/// and the contract come from one read.
pub const InitialCheck = struct {
    /// The entry bytes that the check read. Borrowed from the carrier.
    source: []const u8,
    /// The imports checked with the entry. Borrowed from the same carrier.
    imports: *const ImportSet,
    contract: ?HandlerContract,
    policy: ?HandlerPolicy,
    proof_trace_json: ?[]u8,
    check_ms: u64,

    /// Move the contract, the policy, and the trace out of `checked`.
    pub fn take(checked: *CheckedServe) InitialCheck {
        const initial: InitialCheck = .{
            .source = if (checked.source) |entry| entry.bytes else "",
            .imports = &checked.imports,
            .contract = checked.contract,
            .policy = checked.policy,
            .proof_trace_json = checked.proof_trace_json,
            .check_ms = checked.check_ms,
        };
        checked.contract = null;
        checked.policy = null;
        checked.proof_trace_json = null;
        return initial;
    }

    fn deinit(self: *InitialCheck, allocator: std.mem.Allocator) void {
        if (self.contract) |*contract| contract.deinit(allocator);
        if (self.policy) |*policy| policy.deinit(allocator);
        if (self.proof_trace_json) |trace| allocator.free(trace);
        self.* = undefined;
    }
};

pub const LiveReloadState = struct {
    allocator: std.mem.Allocator,
    server: *Server,
    handler_path: []const u8,
    config: LiveReloadConfig,
    current_contract: ?HandlerContract,
    /// Identity of the running proof, even when the ledger write failed.
    current_sha: ?[64]u8 = null,
    /// Source of `current_contract`, owned. The next reload compares its IR
    /// identity with the new source, so a save that changes nothing but
    /// formatting does not read as a changed dynamic argument.
    current_source: ?[]u8,
    previous_stamp: u64,
    watch_paths: []const []const u8,
    source_dirs: []const []const u8,
    /// Last generation SHA logged to .zttp/proofs.jsonl. Suppresses
    /// duplicate appends when the watcher fires for a no-op save (or when
    /// our own ledger write trips the recursive directory walk).
    last_ledger_sha: ?[std.crypto.hash.sha2.Sha256.digest_length * 2]u8,
    /// Last analyzer `proofTrace` JSON, persisted across recompiles so every
    /// HUD repaint can show the per-property reasoning. Owned; replaced on
    /// each successful analysis.
    proof_trace_json: ?[]u8,
    /// The start check, until `seedInitialProof` installs it. Owned.
    initial: ?InitialCheck,

    pub fn init(
        allocator: std.mem.Allocator,
        server: *Server,
        handler_path: []const u8,
        watch_paths: []const []const u8,
        source_dirs: []const []const u8,
        config: LiveReloadConfig,
        initial: InitialCheck,
    ) LiveReloadState {
        // Engage the contract/proof_cache read-lock on the server's request
        // path now that live reload may swap them concurrently. Set before the
        // watcher thread or any request worker runs, so it is race-free.
        server.reload_active = true;
        return .{
            .allocator = allocator,
            .server = server,
            .handler_path = handler_path,
            .config = config,
            .current_contract = null,
            .current_source = null,
            .previous_stamp = 0,
            .watch_paths = watch_paths,
            .source_dirs = source_dirs,
            .last_ledger_sha = null,
            .proof_trace_json = null,
            .initial = initial,
        };
    }

    pub fn deinit(self: *LiveReloadState) void {
        if (self.current_contract) |*c| c.deinit(self.allocator);
        if (self.current_source) |s| self.allocator.free(s);
        if (self.proof_trace_json) |ptj| self.allocator.free(ptj);
        if (self.initial) |*initial| initial.deinit(self.allocator);
    }

    /// Run the watch-reload loop. Blocks until the server stops.
    pub fn run(self: *LiveReloadState, io: std.Io) !void {
        self.previous_stamp = try computeStamp(io, self.watch_paths, self.source_dirs);
        // The server begins fail-closed while catalog analysis is pending.
        // Always extract and install the initial contract before requests can
        // leave that state, even when the proof HUD is disabled.
        self.seedInitialProof();

        while (self.server.running.load(.acquire)) {
            try std.Io.sleep(io, .fromMilliseconds(self.config.poll_interval_ms), .awake);

            const next_stamp = try computeStamp(io, self.watch_paths, self.source_dirs);
            if (next_stamp == self.previous_stamp) continue;
            self.previous_stamp = next_stamp;

            self.recompileAndSwap();
        }
    }

    /// Run analysis on pre-read source, cleaning up CheckResult. Runs with
    /// `json_mode = true` so structured diagnostics carry their fields; the
    /// terminal HUD reformats them itself via `printDiagnosticLines`.
    fn runAnalysisFromSource(self: *LiveReloadState, source: []const u8) ?AnalysisResult {
        // Each candidate reload reads the project again, so a policy edit takes
        // effect immediately.
        var context = check_context.CheckContext.load(self.allocator, self.config.project_start, self.config.sql_schema_path) catch |err| {
            printReload("Failed to read configured capability policy: {}. Keeping previous handler.\n", .{err});
            return null;
        };
        defer context.deinit(self.allocator);
        const policy_source = context.policy_source;

        // Each import is read once, into the set that the new generation runs.
        const imports = self.allocator.create(ImportSet) catch return null;
        imports.* = .{};
        var capture: CaptureReader = .{ .set = imports, .set_allocator = self.allocator };
        var options = context.options(true);
        options.import_reader = .{ .context = &capture, .read = CaptureReader.read };

        var result = precompile.runCheckOnlyFromSourceWithOptions(
            self.allocator,
            source,
            self.handler_path,
            options,
        ) catch {
            freeImports(self.allocator, imports);
            return null;
        };

        const errors = result.totalErrors();
        var configured_policy: ?HandlerPolicy = null;
        if (errors == 0) {
            if (policy_source) |bytes| {
                configured_policy = zts.handler_policy.parsePolicyJson(self.allocator, bytes) catch {
                    freeImports(self.allocator, imports);
                    result.deinit(self.allocator);
                    return null;
                };
            }
        }

        // Deep-copy diagnostics first so that on failure here, `result.deinit`
        // still frees the contract (we have not stolen it yet).
        const diagnostics = ownDiagnostics(self.allocator, result.json_diagnostics.items) catch {
            freeImports(self.allocator, imports);
            if (configured_policy) |*policy| policy.deinit(self.allocator);
            result.deinit(self.allocator);
            return null;
        };

        const contract = result.contract;
        result.contract = null;
        // Steal the pre-rendered proof trace before deinit frees it.
        const proof_trace_json = result.proof_trace_json;
        result.proof_trace_json = null;
        const failure_stage = firstFailingStage(&result);
        result.deinit(self.allocator);

        return .{
            .contract = contract,
            .errors = errors,
            .failure_stage = failure_stage,
            .diagnostics = diagnostics,
            .proof_trace_json = proof_trace_json,
            .configured_policy = configured_policy,
            .imports = imports,
        };
    }

    const AnalysisResult = struct {
        contract: ?HandlerContract,
        errors: u32,
        failure_stage: []const u8,
        diagnostics: []Diagnostic,
        proof_trace_json: ?[]u8 = null,
        configured_policy: ?HandlerPolicy = null,
        /// The imports that the check read. Moved into the new generation on a swap.
        imports: ?*ImportSet = null,

        fn deinitContract(self: *AnalysisResult, allocator: std.mem.Allocator) void {
            if (self.contract) |*c| c.deinit(allocator);
            self.contract = null;
        }

        fn deinitDiagnostics(self: *AnalysisResult, allocator: std.mem.Allocator) void {
            for (self.diagnostics) |*d| d.deinit(allocator);
            allocator.free(self.diagnostics);
            self.diagnostics = &.{};
        }

        fn deinitImports(self: *AnalysisResult, allocator: std.mem.Allocator) void {
            if (self.imports) |set| freeImports(allocator, set);
            self.imports = null;
        }

        fn deinitConfiguredPolicy(self: *AnalysisResult, allocator: std.mem.Allocator) void {
            if (self.configured_policy) |*policy| policy.deinit(allocator);
            self.configured_policy = null;
        }

        fn configuredPolicy(self: *AnalysisResult) ?*const HandlerPolicy {
            return if (self.configured_policy) |*policy| policy else null;
        }
    };

    fn firstFailingStage(result: *const precompile.CheckResult) []const u8 {
        if (result.parse_errors > 0) return "parse";
        if (result.link_errors > 0) return "link";
        if (result.bool_errors > 0) return "sound";
        if (result.type_errors > 0) return "types";
        if (result.strict_errors > 0) return "strict";
        if (result.verify_errors > 0) return "verify";
        if (result.flow_errors > 0) return "flow";
        if (result.policy_errors > 0) return "policy";
        if (result.totalErrors() > 0) return "spec";
        return "analysis";
    }

    fn recompileAndSwap(self: *LiveReloadState) void {
        var new_code: ?[]const u8 = zts.file_io.readFile(self.allocator, self.handler_path, 10 * 1024 * 1024) catch |err| {
            printReload("Failed to read handler: {}. Keeping previous.\n", .{err});
            return;
        };
        defer if (new_code) |c| self.allocator.free(c);
        // `doSwap` takes the source away from `new_code`, so keep a copy for the
        // identity check of the next reload. Without a copy the next diff reads
        // dynamic arguments strictly.
        const source_copy: ?[]u8 = self.allocator.dupe(u8, new_code.?) catch null;
        defer if (source_copy) |c| self.allocator.free(c);

        var timer = compat.Timer.start() catch null;

        var analysis = self.runAnalysisFromSource(new_code.?) orelse {
            printReload("Recompilation failed. Keeping previous handler.\n", .{});
            return;
        };
        defer if (analysis.contract != null) analysis.deinitContract(self.allocator);
        defer analysis.deinitDiagnostics(self.allocator);
        defer analysis.deinitConfiguredPolicy(self.allocator);
        defer analysis.deinitImports(self.allocator);
        defer if (analysis.proof_trace_json) |ptj| self.allocator.free(ptj);

        const elapsed_ms = if (timer) |*t| t.read() / std.time.ns_per_ms else 0;

        if (analysis.errors > 0) {
            printReload("Compilation failed at {s} ({d} error(s), {d}ms). Keeping previous handler.\n", .{
                analysis.failure_stage,
                analysis.errors,
                elapsed_ms,
            });
            printDiagnosticLines(analysis.diagnostics, new_code, self.handler_path);
            printReload("Next: fix the {s} diagnostic above; the previous handler is still serving.\n", .{analysis.failure_stage});
            return;
        }

        // Adopt the freshest proof trace only after compilation succeeded cleanly.
        if (self.proof_trace_json) |old| self.allocator.free(old);
        self.proof_trace_json = analysis.proof_trace_json;
        analysis.proof_trace_json = null;

        printReload("Change detected in {s} ({d}ms recompile)\n", .{
            std.fs.path.basename(self.handler_path),
            elapsed_ms,
        });
        printDiagnosticLines(analysis.diagnostics, new_code, self.handler_path);

        if (self.config.prove) {
            var new_contract = analysis.contract orelse {
                printReload("No contract extracted. Keeping previous handler.\n", .{});
                return;
            };
            analysis.contract = null;

            const sha_hex = generationSha(new_code.?, analysis.imports orelse &.{});

            if (self.current_contract) |*old_contract| {
                if (self.current_sha) |prev_sha| {
                    if (std.mem.eql(u8, &prev_sha, &sha_hex)) {
                        self.renderHud(&new_contract, old_contract, elapsed_ms, &sha_hex);
                        printProve("No proof delta. Running handler already matches this source.\n", .{});
                        new_contract.deinit(self.allocator);
                        return;
                    }
                }

                var diff = self.diffAgainstCurrent(old_contract, &new_contract, source_copy) catch |err| {
                    printProve("Contract diff failed: {}. Swap blocked (fail-closed in --prove mode).\n", .{err});
                    new_contract.deinit(self.allocator);
                    return;
                };
                defer diff.deinit(self.allocator);

                const classification = diff.classify();

                var manifest = upgrade_verifier.analyzeUpgrade(
                    self.allocator,
                    &diff,
                    classification,
                ) catch |err| {
                    printProve("Upgrade analysis failed: {}. Swap blocked (fail-closed in --prove mode).\n", .{err});
                    new_contract.deinit(self.allocator);
                    return;
                };
                defer manifest.deinit(self.allocator);

                const verdict = manifest.verdict;
                const should_swap = verdict == .safe or verdict == .safe_with_additions or self.config.force_swap;
                if (should_swap) {
                    if (verdict != .safe and verdict != .safe_with_additions) {
                        printProve("Verdict: {s}. Applying anyway (--force-swap).\n", .{verdict.toString()});
                    }
                    if (self.doSwap(&new_code, &analysis.imports, &new_contract, analysis.configuredPolicy())) {
                        self.updateCurrentContract(new_contract, source_copy, sha_hex);
                        if (self.current_contract) |*current| self.renderHud(current, null, elapsed_ms, &sha_hex);
                    } else {
                        new_contract.deinit(self.allocator);
                    }
                } else {
                    self.renderHud(&new_contract, old_contract, elapsed_ms, &sha_hex);
                    printBlockedDetails(&diff, &manifest);
                    printProve("Swap blocked. Fix the breaking change or use --force-swap.\n", .{});
                    new_contract.deinit(self.allocator);
                }
            } else {
                if (self.doSwap(&new_code, &analysis.imports, &new_contract, analysis.configuredPolicy())) {
                    self.updateCurrentContract(new_contract, source_copy, sha_hex);
                    if (self.current_contract) |*current| self.renderHud(current, null, elapsed_ms, &sha_hex);
                } else {
                    new_contract.deinit(self.allocator);
                }
            }
        } else {
            var new_contract = analysis.contract orelse {
                printReload("No contract was extracted. Keeping previous handler.\n", .{});
                return;
            };
            analysis.contract = null;
            if (self.doSwap(&new_code, &analysis.imports, &new_contract, analysis.configuredPolicy())) {
                self.updateCurrentContract(new_contract, source_copy, null);
            } else {
                new_contract.deinit(self.allocator);
            }
        }
    }

    /// Install the start check as the initial proof. It reads and checks nothing:
    /// the pool runs the bytes that the check read, so its contract and policy
    /// describe the code that serves.
    fn seedInitialProof(self: *LiveReloadState) void {
        var initial = self.initial orelse return;
        self.initial = null;
        defer if (initial.policy) |*policy| policy.deinit(self.allocator);

        // Adopt the proof trace of the check.
        if (self.proof_trace_json) |old| self.allocator.free(old);
        self.proof_trace_json = initial.proof_trace_json;
        initial.proof_trace_json = null;

        const contract = initial.contract orelse {
            printProve("Initial proof skipped: no contract extracted.\n", .{});
            return;
        };
        initial.contract = null;

        const sha_hex = generationSha(initial.source, initial.imports);

        self.updateCurrentContract(contract, initial.source, sha_hex);
        self.installRuntimeContract(if (initial.policy) |*policy| policy else null);
        if (self.current_contract) |*current| self.renderHud(current, null, initial.check_ms, &sha_hex);
        printProve("Initial proof ready ({d}ms).\n", .{initial.check_ms});
    }

    fn updateCurrentContract(self: *LiveReloadState, new_contract: HandlerContract, source: ?[]const u8, sha_hex: ?[64]u8) void {
        if (self.current_contract) |*c| c.deinit(self.allocator);
        self.current_contract = new_contract;
        self.current_sha = sha_hex;
        if (sha_hex) |sha| self.tryLogSwap(&new_contract, &sha);
        if (self.current_source) |old| self.allocator.free(old);
        self.current_source = if (source) |s| self.allocator.dupe(u8, s) catch null else null;
    }

    /// Diff the running contract against the new one. With both sources the
    /// diff lifts the unknown-argument rule for an identical program.
    fn diffAgainstCurrent(
        self: *LiveReloadState,
        old_contract: *const HandlerContract,
        new_contract: *const HandlerContract,
        new_source: ?[]const u8,
    ) !contract_diff.ContractDiff {
        if (self.current_source) |old_source| {
            if (new_source) |source| {
                return contract_diff.diffContractsFromSources(self.allocator, old_contract, new_contract, old_source, source);
            }
        }
        return contract_diff.diffContracts(self.allocator, old_contract, new_contract);
    }

    fn installRuntimeContract(self: *LiveReloadState, configured_policy: ?*const HandlerPolicy) void {
        if (self.current_contract) |*hc| {
            const raw = contract_runtime.fromHandlerContract(self.allocator, hc) catch |err| {
                printReload("Failed to build runtime contract: {}.\n", .{err});
                return;
            };
            var validated = contract_runtime.validate(raw, .{}) catch |err| {
                printReload("Contract failed validation: {}.\n", .{err});
                return;
            };
            self.server.installSourceContract(validated, hc, configured_policy) catch |err| {
                validated.deinit();
                printReload("Failed to install runtime policy generation: {}.\n", .{err});
                return;
            };
        }
    }

    /// Dedupe against the last logged sha and append a `kind=swap` row when
    /// the proven facts have actually changed. Failures warn but never block
    /// the swap. `sha_hex` is the hex digest of the generation, computed by
    /// the caller so the HUD render path can share it.
    fn tryLogSwap(
        self: *LiveReloadState,
        contract: *const HandlerContract,
        sha_hex: *const [std.crypto.hash.sha2.Sha256.digest_length * 2]u8,
    ) void {
        if (self.last_ledger_sha) |prev| {
            if (std.mem.eql(u8, sha_hex, &prev)) return;
        }

        appendLedgerEntry(self.allocator, .swap, contract, self.handler_path, sha_hex, null) catch |err| {
            printProve("Proof ledger append failed: {}. Swap continues.\n", .{err});
            return;
        };
        self.last_ledger_sha = sha_hex.*;
    }

    /// Render the live HUD frame for the new contract relative to the running
    /// baseline. Failures degrade silently to a single `[prove]` warning so
    /// a renderer bug can never block a swap. `sha_hex` is the generation
    /// hex digest, shared with the ledger-append path to avoid double-hashing.
    fn renderHud(
        self: *LiveReloadState,
        new_contract: *const HandlerContract,
        baseline_contract: ?*const HandlerContract,
        elapsed_ms: u64,
        sha_hex: *const [std.crypto.hash.sha2.Sha256.digest_length * 2]u8,
    ) void {
        self.renderHudInner(new_contract, baseline_contract, elapsed_ms, sha_hex) catch |err| {
            printProve("HUD render skipped: {}\n", .{err});
        };
    }

    fn renderHudInner(
        self: *LiveReloadState,
        new_contract: *const HandlerContract,
        baseline_contract: ?*const HandlerContract,
        elapsed_ms: u64,
        sha_hex: *const [std.crypto.hash.sha2.Sha256.digest_length * 2]u8,
    ) !void {
        var new_facts = try factsFromContract(self.allocator, new_contract, sha_hex[0..16]);
        defer new_facts.deinit(self.allocator);

        var maybe_baseline_facts: ?review_facts_mod.ReviewFacts = null;
        defer if (maybe_baseline_facts) |*b| b.deinit(self.allocator);
        if (baseline_contract) |bc| {
            const baseline_label: []const u8 = if (self.current_sha) |prev|
                prev[0..16]
            else
                "(unknown)";
            maybe_baseline_facts = try factsFromContract(self.allocator, bc, baseline_label);
        }

        const baseline_ptr: ?*const review_facts_mod.ReviewFacts =
            if (maybe_baseline_facts) |*b| b else null;

        var delta = try review_facts_mod.deriveDelta(self.allocator, &new_facts, baseline_ptr);
        defer delta.deinit(self.allocator);

        // PropertyCauseEntry borrows from the static `property_metas` field
        // names and the contract's static snippets, so the slice lives only
        // as long as new_contract on this stack frame.
        var causes_buf: [4]review_facts_mod.PropertyCauseEntry = undefined;
        var n_causes: usize = 0;
        if (new_contract.property_provenance.causeFor("deterministic")) |c| {
            causes_buf[n_causes] = .{
                .field = "deterministic",
                .line = c.line,
                .column = c.column,
                .snippet = c.snippet,
                .file = c.file,
            };
            n_causes += 1;
        }

        const cx_preview = counterexample_pipeline.buildFromDelta(
            self.handler_path,
            &new_contract.property_provenance,
            &delta,
        );

        const card = review_facts_mod.ProofCard{
            .handler_path = self.handler_path,
            .service_name = "dev",
            .current = &new_facts,
            .baseline = baseline_ptr,
            .delta = &delta,
            .property_causes = causes_buf[0..n_causes],
            .counterexample = cx_preview,
        };

        const recompile_ms: u32 = @intCast(@min(elapsed_ms, std.math.maxInt(u32)));
        var frame: std.Io.Writer.Allocating = .init(self.allocator);
        defer frame.deinit();
        try proof_card_tui.writeProofCardFrame(self.allocator, &card, &frame.writer, .{
            .recompile_ms = recompile_ms,
            .proof_trace_json = self.proof_trace_json,
        });

        var stderr_buf: [16 * 1024]u8 = undefined;
        var stderr_writer = printer_mod.FdWriter.init(std.c.STDERR_FILENO, stderr_buf[0..]);
        try stderr_writer.interface.writeAll(frame.writer.buffered());
        stderr_writer.interface.flush() catch {};
    }

    /// Prepare and submit one source generation. The server owns installation,
    /// metadata invalidation and backing retirement; analysis owners stay alive
    /// through this immediate commit because the candidate policy borrows them.
    fn doSwap(
        self: *LiveReloadState,
        new_code_ptr: *?[]const u8,
        imports_ptr: *?*ImportSet,
        runtime_contract: ?*const HandlerContract,
        configured_policy: ?*const HandlerPolicy,
    ) bool {
        var candidate = self.server.prepareSourceGeneration(
            self.allocator,
            new_code_ptr,
            self.handler_path,
            runtime_contract,
            configured_policy,
        ) catch |err| {
            printSwapFailure(err, "prepare");
            return false;
        };
        defer candidate.deinit();
        // The new generation owns its imports from here, with its code.
        candidate.source.?.imports = imports_ptr.*;
        imports_ptr.* = null;
        const invalidated = self.server.replaceSourceGeneration(&candidate) catch |err| {
            printSwapFailure(err, "install");
            return false;
        };
        printReload("Handler swapped. {d} runtime(s) invalidated.\n", .{invalidated});
        return true;
    }
};

// ---------------------------------------------------------------------------
// Output formatting
/// Keep the source SHA for a standalone entry. Frame each field of a module
/// graph so moving bytes across file boundaries changes the identity.
fn generationSha(source: []const u8, imports: *const ImportSet) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    if (imports.count() != 0) hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, source.len)));
    hash.update(source);
    var it = imports.files.iterator();
    while (it.next()) |file| {
        for ([_][]const u8{ file.key_ptr.*, file.value_ptr.* }) |field| {
            hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, field.len)));
            hash.update(field);
        }
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// Free a set that `runAnalysisFromSource` allocated with `allocator`.
fn freeImports(allocator: std.mem.Allocator, set: *ImportSet) void {
    set.deinit(allocator);
    allocator.destroy(set);
}

fn printSwapFailure(err: anyerror, stage: []const u8) void {
    switch (err) {
        error.UnsupportedRuntimeAuthority => printReload("New handler uses retired runtime authority. Live swap refused; the old handler stays active.\n", .{}),
        error.GuardedGenerationSwapRefused => printReload("Running artifact guards capability resources at run time. Live swap refused; the old handler stays active.\n", .{}),
        error.UncheckedDynamicCapability => printReload("New handler computes a capability resource, which only a checked build can install. Live swap refused; the old handler stays active.\n", .{}),
        else => printReload("Failed to {s} handler generation: {}. Keeping previous handler active.\n", .{ stage, err }),
    }
}

// ---------------------------------------------------------------------------

/// Derive the flattened intent + behavior summary the contract already
/// carries. Counts only - intent assertions are author examples, never proof
/// obligations, so this does not influence any verdict.
fn intentSummaryFromContract(contract: *const HandlerContract) review_facts_mod.ReviewFacts.IntentSummary {
    var failure_paths: usize = 0;
    for (contract.behaviors.items) |b| {
        if (b.is_failure_path) failure_paths += 1;
    }
    return .{
        .assertion_count = if (contract.intent) |i| i.assertions.items.len else 0,
        .dynamic = if (contract.intent) |i| i.dynamic else false,
        .behavior_paths = contract.behaviors.items.len,
        .failure_paths = failure_paths,
    };
}

/// Project a HandlerContract into the persisted-and-rendered ReviewFacts
/// shape. Used by both the HUD render path and the proof-ledger append path
/// so dev mode and the ledger never disagree on the proven surface.
pub fn factsFromContract(
    allocator: std.mem.Allocator,
    contract: *const HandlerContract,
    contract_sha: []const u8,
) !review_facts_mod.ReviewFacts {
    var extract = try deploy_manifest.extractProvenFacts(allocator, contract);
    defer allocator.free(extract.routes_buf);

    // No capability statement reads as no capabilities for display purposes.
    const caps_slice = if (contract.capabilities) |*caps| caps.slice() else &[_]zts.module_binding.ModuleCapability{};
    const cap_names = try allocator.alloc([]const u8, caps_slice.len);
    defer allocator.free(cap_names);
    for (caps_slice, 0..) |cap, i| cap_names[i] = @tagName(cap);

    const spec_states = try buildSpecStates(allocator, contract);
    defer allocator.free(spec_states);

    var facts = try review_facts_mod.ReviewFacts.fromProvenFacts(
        allocator,
        &extract.facts,
        cap_names,
        contract_sha,
        spec_states,
    );
    // Denormalise the intent + behavior summary the contract already carries so
    // the HUD and ledger can render counts without re-walking the contract.
    facts.setIntentSummary(intentSummaryFromContract(contract));
    return facts;
}

fn buildSpecStates(
    allocator: std.mem.Allocator,
    contract: *const HandlerContract,
) ![]review_facts_mod.SpecState {
    const decls = contract.declared_specs.items;
    const out = try allocator.alloc(review_facts_mod.SpecState, decls.len);
    errdefer allocator.free(out);
    for (decls, 0..) |name, i| {
        out[i] = spec_diagnostic.specStateFor(contract, name);
    }
    return out;
}

/// Compute a hash over all watched paths (files and directory contents) and
/// over the compile inputs of each source directory. No walk enters a directory
/// that `project_config.isToolDirectory` names.
fn computeStamp(io: std.Io, paths: []const []const u8, source_dirs: []const []const u8) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (paths) |path| {
        try foldPathIntoHash(io, &hash, path);
    }
    for (source_dirs) |dir| {
        foldSourceDirIntoHash(io, &hash, dir);
    }
    return hash.final();
}

/// The next entry of a watched tree. The walk passes over a tool directory
/// and enters each other one. A directory that does not open ends the walk, as
/// a read error does.
fn nextWatched(walker: *std.Io.Dir.SelectiveWalker, io: std.Io) ?std.Io.Dir.Walker.Entry {
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .directory) return entry;
        if (project_config.isToolDirectory(entry.basename)) continue;
        walker.enter(io, entry) catch return null;
        return entry;
    }
    return null;
}

fn foldPathIntoHash(io: std.Io, hash: *std.hash.Wyhash, path: []const u8) !void {
    const stat = std.Io.Dir.statFile(std.Io.Dir.cwd(), io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };

    hash.update(path);
    hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    hash.update(std.mem.asBytes(&stat.size));

    if (stat.kind != .directory) return;

    var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var walker = dir.walkSelectively(std.heap.smp_allocator) catch return;
    defer walker.deinit();

    while (nextWatched(&walker, io)) |entry| {
        const entry_stat = std.Io.Dir.statFile(entry.dir, io, entry.basename, .{}) catch continue;
        hash.update(entry.path);
        hash.update(std.mem.asBytes(&entry_stat.mtime.nanoseconds));
        hash.update(std.mem.asBytes(&entry_stat.size));
    }
}

/// Fold the compile inputs under a lone handler directory (see
/// `shared.isCompileInput`). The directory's own stat and its subdirectories'
/// stats are left out: a create or delete of a database, WAL, or log file
/// moves a directory mtime, and that is not a compile input.
fn foldSourceDirIntoHash(io: std.Io, hash: *std.hash.Wyhash, path: []const u8) void {
    var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var walker = dir.walkSelectively(std.heap.smp_allocator) catch return;
    defer walker.deinit();

    while (nextWatched(&walker, io)) |entry| {
        if (entry.kind != .file or !shared.isCompileInput(entry.basename)) continue;
        const entry_stat = std.Io.Dir.statFile(entry.dir, io, entry.basename, .{}) catch continue;
        hash.update(entry.path);
        hash.update(std.mem.asBytes(&entry_stat.mtime.nanoseconds));
        hash.update(std.mem.asBytes(&entry_stat.size));
    }
}

fn printReload(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[reload] " ++ fmt, args);
}

fn printProve(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[prove]  " ++ fmt, args);
}

// Render the breaking entries from the already-computed contract diff and
// upgrade manifest. Without this the developer only sees "Swap blocked" and
// has to re-derive what regressed; the diff and manifest already hold the
// answer (live_reload computes both just above this call site).
fn printBlockedDetails(
    diff: *const contract_diff.ContractDiff,
    manifest: *const upgrade_verifier.UpgradeManifest,
) void {
    printProve("Verdict: {s}. Breaking changes:\n", .{manifest.verdict.toString()});

    for (manifest.property_regressions.items) |r| {
        printProve("  property {s} regressed: true -> false ({s})\n", .{
            r.field,
            r.severity.toString(),
        });
    }
    for (diff.routes.items) |r| {
        if (r.status == .removed) printProve("  route removed: {s}\n", .{r.pattern});
    }
    for (diff.api_route_changes.items) |r| {
        if (r.status == .removed) {
            printProve("  api route removed: {s} {s}\n", .{ r.method, r.path });
        } else if (r.response == .breaking) {
            printProve("  api route response changed: {s} {s}\n", .{ r.method, r.path });
        }
    }
    for (diff.env_changes.items) |c| {
        if (c.status == .added) printProve("  env var now required: {s}\n", .{c.value});
    }
    for (diff.egress_changes.items) |c| {
        if (c.status == .added) printProve("  egress host added: {s}\n", .{c.value});
    }
    if (manifest.behavioral) |b| {
        if (b.removed > 0) printProve("  behavioral paths removed: {d}\n", .{b.removed});
        if (b.response_changed > 0) printProve("  behavioral responses changed: {d}\n", .{b.response_changed});
    }
}

fn mentionsAiRelevantProof(proof_unlocked: []const u8) bool {
    return std.mem.find(u8, proof_unlocked, "deterministic") != null or
        std.mem.find(u8, proof_unlocked, "Result") != null or
        std.mem.find(u8, proof_unlocked, "replayable") != null;
}

/// Render compile diagnostics to stderr. Restriction-class diagnostics (ZTS001) get
/// a framed why/buys/try block so first-time authors read the cut as deliberate
/// design rather than a linter rule. `source`, when non-null, gates the
/// in-frame code excerpt; pass the same buffer that was just analyzed.
fn printDiagnosticLines(diagnostics: []const Diagnostic, source: ?[]const u8, handler_path: []const u8) void {
    const tty = shared.stderrIsTty();
    var stderr_buf: [8 * 1024]u8 = undefined;
    var stderr_writer = printer_mod.FdWriter.init(std.c.STDERR_FILENO, stderr_buf[0..]);
    writeDiagnosticLines(&stderr_writer.interface, diagnostics, source, handler_path, tty) catch {};
    stderr_writer.interface.flush() catch {};
}

fn writeDiagnosticLines(
    writer: *std.Io.Writer,
    diagnostics: []const Diagnostic,
    source: ?[]const u8,
    handler_path: []const u8,
    tty: bool,
) !void {
    for (diagnostics) |d| {
        if (std.mem.eql(u8, d.code, "ZTS001")) {
            try writeRestrictionFrame(writer, d, source, handler_path, tty);
            continue;
        }
        if (std.mem.eql(u8, d.severity, "error")) {
            try writer.print("  {s}:{d}:{d}: {s}: {s}\n", .{ d.file, d.line, d.column, d.code, d.message });
        } else {
            try writer.print("  {s}:{d}:{d}: {s}[{s}]: {s}\n", .{ d.file, d.line, d.column, d.severity, d.code, d.message });
        }
        if (d.suggestion) |s| try writer.print("      hint: {s}\n", .{s});
    }
}

fn writeRestrictionFrame(
    writer: *std.Io.Writer,
    d: Diagnostic,
    source: ?[]const u8,
    handler_path: []const u8,
    tty: bool,
) !void {
    const c = shared.palette(tty);

    const feature = json_diag.extractFeatureFromMessage(d.message);
    const info: ?json_diag.RestrictionInfo = if (feature) |name| json_diag.lookupRestriction(name) else null;
    const display_name = if (info) |i| i.name else feature orelse "";

    try writer.writeByte('\n');
    try writer.print("  {s}restriction{s} {s}{s}{s}\n", .{ c.red, c.reset, c.bold, display_name, c.reset });
    try writer.print("  {s}----------------------------------------------------------------------{s}\n", .{ c.dim, c.reset });
    try writer.print("  {s}{s}:{d}:{d}{s}\n", .{ c.dim, d.file, d.line, d.column, c.reset });

    // `source` is the handler's text. A row in another file has no line there.
    const handler_source: ?[]const u8 = if (std.mem.eql(u8, d.file, handler_path)) source else null;
    if (handler_source) |src| {
        if (zts.sourceLine(src, d.line)) |line_text| {
            try writer.print("    {d} | {s}\n", .{ d.line, line_text });
        }
    }

    if (info) |i| {
        try writer.print("  {s}why{s}    {s}\n", .{ c.bold, c.reset, i.blocked_reason });
        // Restrictions that buy determinism, Result narrowing, or replayable
        // behavior get a quiet AI-substrate tail. These are exactly the
        // properties an AI coding agent needs in order to safely refactor
        // around the handler without re-verifying every effect.
        const ai_tail: []const u8 = if (mentionsAiRelevantProof(i.proof_unlocked))
            " (also: an AI assistant can refactor against this)"
        else
            "";
        try writer.print("  {s}buys{s}   removing this unlocks: {s}{s}\n", .{ c.green, c.reset, i.proof_unlocked, ai_tail });
        try writer.print("  {s}try{s}    {s}\n", .{ c.yellow, c.reset, i.alternative });
    } else if (d.suggestion) |s| {
        try writer.print("  {s}try{s}    {s}\n", .{ c.yellow, c.reset, s });
    }
    try writer.writeByte('\n');
}

/// Dupe each parser/checker JsonDiagnostic into an owned Diagnostic
/// so the slice survives `CheckResult.deinit`. On allocation failure mid-
/// loop, frees what has already been duped and propagates `error.OutOfMemory`.
fn ownDiagnostics(allocator: std.mem.Allocator, source: []const json_diag.JsonDiagnostic) ![]Diagnostic {
    var owned = try allocator.alloc(Diagnostic, source.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) owned[i].deinit(allocator);
        allocator.free(owned);
    }
    while (filled < source.len) : (filled += 1) {
        const src = source[filled];
        const code = try allocator.dupe(u8, src.code);
        errdefer allocator.free(code);
        const severity = try allocator.dupe(u8, src.severity);
        errdefer allocator.free(severity);
        const file = try allocator.dupe(u8, src.file);
        errdefer allocator.free(file);
        const message = try allocator.dupe(u8, src.message);
        errdefer allocator.free(message);
        const suggestion = if (src.suggestion) |s| try allocator.dupe(u8, s) else null;
        owned[filled] = .{
            .code = code,
            .severity = severity,
            .file = file,
            .line = src.line,
            .column = src.column,
            .message = message,
            .suggestion = suggestion,
        };
    }
    return owned;
}

/// Project the contract into ReviewFacts and append a row to
/// `.zttp/proofs.jsonl`. `sha_hex` is the SHA-256 of the checked generation
/// (callers that have already computed it for the HUD pass it in).
pub fn appendLedgerEntry(
    allocator: std.mem.Allocator,
    kind: proof_ledger.EventKind,
    contract: *const HandlerContract,
    handler_path: []const u8,
    sha_hex: []const u8,
    service_name: ?[]const u8,
) !void {
    var facts = try factsFromContract(allocator, contract, sha_hex);
    defer facts.deinit(allocator);

    try proof_ledger.appendEvent(allocator, .{
        .kind = kind,
        .facts = &facts,
        .handler_path = handler_path,
        .service_name = service_name,
    });
}

// ============================================================================
// Tests
// ============================================================================

test "LiveReloadConfig defaults" {
    const config = LiveReloadConfig{};
    try std.testing.expect(!config.prove);
    try std.testing.expect(!config.force_swap);
    try std.testing.expectEqual(@as(i64, 250), config.poll_interval_ms);
}

test "retired contract obligations cannot reach the live reload pool" {
    const allocator = std.testing.allocator;
    const contracts = [_][]const u8{
        "{\"modules\":[],\"durable\":{\"used\":true}}",
        "{\"modules\":[],\"scope\":{\"used\":true}}",
        "{\"modules\":[],\"serviceCalls\":[{}]}",
        "{\"modules\":[],\"workflowCalls\":[{}]}",
        "{\"modules\":[],\"sagas\":[{}]}",
    };
    for (contracts) |json| {
        try std.testing.expectError(
            error.UnsupportedRuntimeAuthority,
            zts.handler_contract.parseFromJson(allocator, json),
        );
    }
}

test "ownDiagnostics unwinds partial per-field allocations on OOM" {
    const sample = [_]json_diag.JsonDiagnostic{
        .{
            .code = "ZTS001",
            .severity = "error",
            .file = "handler.ts",
            .line = 1,
            .column = 1,
            .message = "unsupported feature",
            .suggestion = "use alternative",
        },
    };
    // Probe each allocation failure point inside ownDiagnostics; std.testing.allocator
    // fails the test immediately if any prior field dupe leaks on OOM.
    for (0..6) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        try std.testing.expectError(error.OutOfMemory, ownDiagnostics(failing.allocator(), &sample));
    }
}

test "writeDiagnosticLines: ZTS001 renders framed restriction rationale" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const diagnostics = [_]Diagnostic{.{
        .code = @constCast("ZTS001"),
        .severity = @constCast("error"),
        .file = @constCast("handler.ts"),
        .line = 2,
        .column = 5,
        .message = @constCast("'try/catch' is not supported"),
        .suggestion = @constCast("use Result types for error handling"),
    }};
    const source =
        \\function handler(req) {
        \\    try {
        \\        return Response.text("ok");
        \\    } catch (err) {
        \\        return Response.text("bad", { status: 500 });
        \\    }
        \\}
    ;

    try writeDiagnosticLines(&aw.writer, &diagnostics, source, "handler.ts", false);
    const out = aw.writer.buffered();
    try std.testing.expect(std.mem.find(u8, out, "restriction try/catch") != null);
    try std.testing.expect(std.mem.find(u8, out, "handler.ts:2:5") != null);
    try std.testing.expect(std.mem.find(u8, out, "2 |     try {") != null);
    try std.testing.expect(std.mem.find(u8, out, "why    exceptions are an invisible second return channel") != null);
    try std.testing.expect(std.mem.find(u8, out, "buys   removing this unlocks: Result narrowing") != null);
    try std.testing.expect(std.mem.find(u8, out, "try    use Result types and check .ok") != null);
}

test "writeDiagnosticLines: unknown ZTS001 falls back to suggestion" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const diagnostics = [_]Diagnostic{.{
        .code = @constCast("ZTS001"),
        .severity = @constCast("error"),
        .file = @constCast("handler.ts"),
        .line = 1,
        .column = 1,
        .message = @constCast("'future syntax' is not supported"),
        .suggestion = @constCast("rewrite it explicitly"),
    }};

    try writeDiagnosticLines(&aw.writer, &diagnostics, null, "handler.ts", false);
    const out = aw.writer.buffered();
    try std.testing.expect(std.mem.find(u8, out, "restriction future syntax") != null);
    try std.testing.expect(std.mem.find(u8, out, "try    rewrite it explicitly") != null);
    try std.testing.expect(std.mem.find(u8, out, "why    ") == null);
    try std.testing.expect(std.mem.find(u8, out, "buys   ") == null);
}

test "writeDiagnosticLines: a ZTS001 row in another file prints no handler source line" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const diagnostics = [_]Diagnostic{.{
        .code = @constCast("ZTS001"),
        .severity = @constCast("error"),
        .file = @constCast("dep.ts"),
        .line = 2,
        .column = 5,
        .message = @constCast("'try/catch' is not supported"),
        .suggestion = @constCast("use Result types for error handling"),
    }};
    const handler_source =
        \\function handler(req) {
        \\    return Response.text("handler line two");
        \\}
    ;

    try writeDiagnosticLines(&aw.writer, &diagnostics, handler_source, "handler.ts", false);
    const out = aw.writer.buffered();
    try std.testing.expect(std.mem.find(u8, out, "dep.ts:2:5") != null);
    try std.testing.expect(std.mem.find(u8, out, "handler line two") == null);
}

test "writeDiagnosticLines: non-ZTS001 keeps compact diagnostic form" {
    const allocator = std.testing.allocator;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const diagnostics = [_]Diagnostic{.{
        .code = @constCast("ZTS308"),
        .severity = @constCast("error"),
        .file = @constCast("handler.ts"),
        .line = 7,
        .column = 11,
        .message = @constCast("unchecked optional use"),
        .suggestion = @constCast("guard with !== undefined"),
    }};

    try writeDiagnosticLines(&aw.writer, &diagnostics, null, "handler.ts", false);
    try std.testing.expectEqualStrings(
        "  handler.ts:7:11: ZTS308: unchecked optional use\n      hint: guard with !== undefined\n",
        aw.writer.buffered(),
    );
}

test "firstFailingStage names the earliest failing analyzer stage" {
    var check = precompile.CheckResult{ .strict_errors = 1, .verify_errors = 1 };
    try std.testing.expectEqualStrings("strict", LiveReloadState.firstFailingStage(&check));

    check = .{ .parse_errors = 1, .strict_errors = 1 };
    try std.testing.expectEqualStrings("parse", LiveReloadState.firstFailingStage(&check));

    check = .{};
    try std.testing.expectEqualStrings("analysis", LiveReloadState.firstFailingStage(&check));
}

test "factsFromContract projects intent and behavior summary" {
    const allocator = std.testing.allocator;
    const hc = zts.handler_contract;

    var contract = hc.emptyContract(try allocator.dupe(u8, "h.ts"));
    defer contract.deinit(allocator);

    // One intent assertion, not dynamic.
    var intent = hc.IntentInfo{};
    try intent.assertions.append(allocator, .{
        .name = try allocator.dupe(u8, "smoke"),
        .method = try allocator.dupe(u8, "GET"),
        .path = try allocator.dupe(u8, "/"),
    });
    contract.intent = intent;

    // Two behavior paths, one a failure path.
    try contract.behaviors.append(allocator, .{
        .route_method = try allocator.dupe(u8, "GET"),
        .route_pattern = try allocator.dupe(u8, "/"),
        .conditions = .empty,
        .io_sequence = .empty,
        .response_status = .{ .known = 200 },
        .io_depth = 0,
        .is_failure_path = false,
    });
    try contract.behaviors.append(allocator, .{
        .route_method = try allocator.dupe(u8, "GET"),
        .route_pattern = try allocator.dupe(u8, "/"),
        .conditions = .empty,
        .io_sequence = .empty,
        .response_status = .{ .known = 500 },
        .io_depth = 0,
        .is_failure_path = true,
    });

    var facts = try factsFromContract(allocator, &contract, "deadbeefdeadbeef");
    defer facts.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), facts.intent_assertion_count);
    try std.testing.expectEqual(false, facts.intent_dynamic);
    try std.testing.expectEqual(@as(usize, 2), facts.behavior_path_count);
    try std.testing.expectEqual(@as(usize, 1), facts.failure_path_count);
}

test "stamp of a lone handler directory changes when an imported module changes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "import { a } from \"./utils.ts\";" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "utils.ts", .data = "export const a = 1;" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    const before = try computeStamp(std.testing.io, &.{}, &.{dir});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "utils.ts", .data = "export const a = 12345;" });
    const after = try computeStamp(std.testing.io, &.{}, &.{dir});
    try std.testing.expect(before != after);
}

test "a lone handler watch ignores node_modules and follows dist" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "node_modules/pkg");
    try tmp.dir.createDirPath(std.testing.io, "lib/dist");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "import { a } from \"./lib/utils.ts\";" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lib/utils.ts", .data = "export const a = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/pkg/index.ts", .data = "export const b = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lib/dist/out.ts", .data = "export const c = 1;" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    var watch = try shared.buildWatchSet(allocator, &.{handler_path});
    defer watch.deinit(allocator);

    const before = try computeStamp(std.testing.io, watch.paths, watch.source_dirs);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/pkg/index.ts", .data = "export const b = 12345;" });
    try std.testing.expectEqual(before, try computeStamp(std.testing.io, watch.paths, watch.source_dirs));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lib/dist/out.ts", .data = "export const c = 12345;" });
    const after_dist = try computeStamp(std.testing.io, watch.paths, watch.source_dirs);
    try std.testing.expect(before != after_dist);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "lib/utils.ts", .data = "export const a = 12345;" });
    const after_import = try computeStamp(std.testing.io, watch.paths, watch.source_dirs);
    try std.testing.expect(after_dist != after_import);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "export const a = 1;" });
    try std.testing.expect(after_import != try computeStamp(std.testing.io, watch.paths, watch.source_dirs));
}

test "a watched tree ignores writes under .git and node_modules" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src/.git");
    try tmp.dir.createDirPath(std.testing.io, "src/node_modules");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zttp.json", .data = "{\"entry\":\"src/handler.ts\"}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/handler.ts", .data = "export const a = 1;" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/.git/index", .data = "1" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/node_modules/index.js", .data = "1" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "src/handler.ts", allocator);
    defer allocator.free(handler_path);
    var watch = try shared.buildWatchSet(allocator, &.{handler_path});
    defer watch.deinit(allocator);

    const before = try computeStamp(std.testing.io, watch.paths, watch.source_dirs);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/.git/index", .data = "12345" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/.git/index.lock", .data = "1" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/node_modules/index.js", .data = "12345" });
    try std.testing.expectEqual(before, try computeStamp(std.testing.io, watch.paths, watch.source_dirs));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/handler.ts", .data = "export const a = 12345;" });
    try std.testing.expect(before != try computeStamp(std.testing.io, watch.paths, watch.source_dirs));
}

test "stamp of a lone handler directory ignores database and log files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "export const a = 1;" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    const before = try computeStamp(std.testing.io, &.{}, &.{dir});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "todo.sqlite", .data = "db" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "todo.sqlite-wal", .data = "wal" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "todo.sqlite-shm", .data = "shm" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "watch.log", .data = "log" });
    const after = try computeStamp(std.testing.io, &.{}, &.{dir});
    try std.testing.expectEqual(before, after);
}

test "stamp of a lone handler directory changes when a sql schema changes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "schema.sql", .data = "CREATE TABLE t (a INTEGER);" });
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);

    const before = try computeStamp(std.testing.io, &.{}, &.{dir});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "schema.sql", .data = "CREATE TABLE t (a INTEGER, b TEXT);" });
    const after = try computeStamp(std.testing.io, &.{}, &.{dir});
    try std.testing.expect(before != after);
}

test "watch start installs the contract of the bytes that the start check read" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try proof_ledger.chdirTmpForTest(&tmp);
    defer allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "import { env } from \"zttp:env\";\nfunction handler(req: Request): Proof<Response, \"deterministic\"> { env(\"OLD_KEY\"); return Response.text(\"ok\"); }" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);
    var checked = try serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card);
    defer checked.deinit(allocator);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = "import { env } from \"zttp:env\";\nfunction handler(req: Request): Proof<Response, \"deterministic\"> { env(\"NEW_KEY\"); return Response.text(\"ok\"); }" });

    var server = try Server.init(allocator, .{ .handler = .{ .checked_file = &checked.source.? }, .pool_size = 1 });
    defer server.deinit();
    var live = LiveReloadState.init(allocator, &server, handler_path, &.{}, &.{}, .{}, InitialCheck.take(&checked));
    defer live.deinit();
    live.seedInitialProof();

    const contract = live.current_contract orelse return error.TestExpectedContract;
    try std.testing.expectEqual(@as(usize, 1), contract.env.literal.items.len);
    try std.testing.expectEqualStrings("OLD_KEY", contract.env.literal.items[0]);
}

const import_test_handler = "import { word } from \"./dep.ts\"; function handler(req: Request): Proof<Response, \"deterministic\"> { return Response.text(word()); }";

fn importTestDep(word: []const u8, buffer: []u8) []const u8 {
    return std.fmt.bufPrint(buffer, "export function word(): string {{ return \"{s}\"; }}", .{word}) catch unreachable;
}

fn bodyOfRequest(allocator: std.mem.Allocator, server: *Server) ![]u8 {
    var req: @import("http_types.zig").HttpRequestOwned = .{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer req.deinit(allocator);
    var response = try server.pool.?.executeHandler(req.asView());
    defer response.deinit();
    return allocator.dupe(u8, response.body);
}

test "an ephemeral server builds each runtime from the import bytes that the check read" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try proof_ledger.chdirTmpForTest(&tmp);
    defer allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};
    var buffer: [128]u8 = undefined;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = import_test_handler });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = importTestDep("old", &buffer) });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);

    var checked = try serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card);
    defer checked.deinit(allocator);
    var server = try Server.init(allocator, .{
        .handler = .{ .checked_file = &checked.source.? },
        .runtime_config = .{ .imports = &checked.imports },
        .lifecycle_override = .ephemeral,
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer server.deinit();
    try server.start();
    server.pool.?.setPoolingPolicy(.ephemeral);

    const first = try bodyOfRequest(allocator, &server);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("old", first);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = importTestDep("new", &buffer) });
    const second = try bodyOfRequest(allocator, &server);
    defer allocator.free(second);
    try std.testing.expectEqualStrings("old", second);
    // A policy recycle builds the replacement runtime after the request, so the
    // build that follows the rewrite serves the third request.
    const third = try bodyOfRequest(allocator, &server);
    defer allocator.free(third);
    try std.testing.expectEqualStrings("old", third);
}

test "a watch reload swaps in an import edit and keeps the old generation when the check refuses" {
    try expectImportReload(.{});
}

test "a proved watch reload swaps in an import edit and keeps the old generation when the check refuses" {
    try expectImportReload(.{ .prove = true });
}

fn expectImportReload(config: LiveReloadConfig) !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try proof_ledger.chdirTmpForTest(&tmp);
    defer allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = import_test_handler });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = "import { leaf } from \"./leaf.ts\"; export function word(): string { return leaf(); }" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "leaf.ts", .data = "export function leaf(): string { return \"old\"; }" });
    const handler_path = try tmp.dir.realPathFileAlloc(std.testing.io, "handler.ts", allocator);
    defer allocator.free(handler_path);

    var checked = try serve_policy.checkServeSource(allocator, .{ .entry_file = handler_path }, handler_path, null, .proof_card);
    defer checked.deinit(allocator);
    var server = try Server.init(allocator, .{
        .handler = .{ .checked_file = &checked.source.? },
        .runtime_config = .{ .imports = &checked.imports },
        .lifecycle_override = .ephemeral,
        .log_requests = false,
        .pool_size = 1,
        .port = 0,
    });
    defer server.deinit();
    try server.start();
    server.pool.?.setPoolingPolicy(.ephemeral);
    var live = LiveReloadState.init(allocator, &server, handler_path, &.{}, &.{}, config, InitialCheck.take(&checked));
    defer live.deinit();
    live.seedInitialProof();

    const before = try bodyOfRequest(allocator, &server);
    defer allocator.free(before);
    try std.testing.expectEqualStrings("old", before);

    live.recompileAndSwap();
    const events = try proof_ledger.readEvents(allocator);
    defer proof_ledger.freeEvents(allocator, events);
    try std.testing.expectEqual(1, events.len);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "leaf.ts", .data = "export function leaf(): string { return \"new\"; }" });
    live.recompileAndSwap();
    const swapped = try bodyOfRequest(allocator, &server);
    defer allocator.free(swapped);
    try std.testing.expectEqualStrings("new", swapped);

    // A ledger failure must not prevent a later revert to the last logged source.
    const ledger = proof_ledger.ledgerPath();
    try tmp.dir.rename(ledger, tmp.dir, "saved-ledger", std.testing.io);
    try tmp.dir.createDir(std.testing.io, ledger, .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "leaf.ts", .data = "export function leaf(): string { return \"unlogged\"; }" });
    live.recompileAndSwap();
    const unlogged = try bodyOfRequest(allocator, &server);
    defer allocator.free(unlogged);
    try std.testing.expectEqualStrings("unlogged", unlogged);

    try tmp.dir.deleteDir(std.testing.io, ledger);
    try tmp.dir.rename("saved-ledger", tmp.dir, ledger, std.testing.io);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "leaf.ts", .data = "export function leaf(): string { return \"new\"; }" });
    live.recompileAndSwap();
    const reverted = try bodyOfRequest(allocator, &server);
    defer allocator.free(reverted);
    try std.testing.expectEqualStrings("new", reverted);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dep.ts", .data = "export function word(): string { return 1; }" });
    var refused = live.runAnalysisFromSource(import_test_handler) orelse return error.TestExpectedAnalysis;
    defer refused.deinitContract(allocator);
    defer refused.deinitDiagnostics(allocator);
    defer refused.deinitConfiguredPolicy(allocator);
    defer refused.deinitImports(allocator);
    defer if (refused.proof_trace_json) |trace| allocator.free(trace);
    try std.testing.expect(refused.errors > 0);
    live.recompileAndSwap();
    const kept = try bodyOfRequest(allocator, &server);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("new", kept);
    const kept_again = try bodyOfRequest(allocator, &server);
    defer allocator.free(kept_again);
    try std.testing.expectEqualStrings("new", kept_again);
}

const ReadCounter = struct {
    count: usize = 0,

    fn read(context: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *ReadCounter = @ptrCast(@alignCast(context));
        self.count += 1;
        return zts.file_io.readFile(allocator, path, 1024 * 1024);
    }
};

test "the check reads each import once, also a file that two importers share" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const old_cwd = try proof_ledger.chdirTmpForTest(&tmp);
    defer allocator.free(old_cwd);
    defer std.Io.Threaded.chdir(old_cwd) catch {};
    const handler_source = "import { a } from \"./a.ts\"; import { b } from \"./b.ts\"; function handler(req: Request): Proof<Response, \"deterministic\"> { return Response.text([a(), b()].join(\"\")); }";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "handler.ts", .data = handler_source });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.ts", .data = "import { shared } from \"./shared.ts\"; export function a(): string { return shared(); }" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.ts", .data = "import { shared } from \"./shared.ts\"; export function b(): string { return shared(); }" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shared.ts", .data = "export function shared(): string { return \"s\"; }" });

    var reads: ReadCounter = .{};
    var imports: checked_source.ImportSet = .{};
    defer imports.deinit(allocator);
    var capture: CaptureReader = .{
        .set = &imports,
        .set_allocator = allocator,
        .inner = .{ .context = &reads, .read = ReadCounter.read },
    };
    var result = try precompile.runCheckOnlyFromSourceWithOptions(allocator, handler_source, "handler.ts", .{
        .import_reader = .{ .context = &capture, .read = CaptureReader.read },
    });
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 0), result.totalErrors());
    try std.testing.expectEqual(@as(usize, 3), reads.count);
    try std.testing.expectEqual(@as(usize, 3), imports.count());
    try std.testing.expectEqualStrings("export function shared(): string { return \"s\"; }", try imports.get(allocator, "shared.ts") orelse return error.MissingImport);
}
