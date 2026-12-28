//! Lock-free pool of per-request JS runtimes plus the lifecycle/audit
//! machinery that decides when to reuse, recycle, or evict a runtime.
//! `HandlerInstance` itself lives in handler_instance.zig.
//! This file is also the root of the `runtime_instance` module, which the
//! benchmark harness in `packages/runtime/bench/` imports.

const std = @import("std");
const builtin = @import("builtin");
const zq = @import("zts");
const compat = zq.compat;

const contract_runtime = @import("contract_runtime.zig");
const http_types = @import("http_types.zig");
const embedded_handler = @import("embedded_handler");

const runtime_config_mod = @import("runtime_config.zig");
const ImportSet = @import("checked_source.zig").ImportSet;
pub const RuntimeConfig = runtime_config_mod.RuntimeConfig;
const RuntimePolicyGeneration = @import("runtime_policy_generation.zig").RuntimePolicyGeneration;
const openTraceFile = runtime_config_mod.openTraceFile;

pub const HttpRequestView = http_types.HttpRequestView;
const HttpResponse = http_types.HttpResponse;
const HttpRequestOwned = http_types.HttpRequestOwned;

const handler_instance = @import("handler_instance.zig");
const unchecked = @import("unchecked_bytecode.zig");
pub const HandlerInstance = handler_instance.HandlerInstance;
const PreparedEvalSource = @import("execution_spec.zig").PreparedEvalSource;
const panic_recovery = @import("panic_recovery.zig");

/// Concrete facts installed with a source/policy generation. They contain no
/// acceptance authority; the server derives them before entering the pool.
pub const ServingSettings = struct {
    handler_proof: @import("fault_explain.zig").Proof = .{},
    pooling_policy: contract_runtime.PoolingPolicy,
};

/// A capability policy for one source generation, and how the pool installs it.
pub const SourcePolicy = struct {
    policy: zq.RuntimePolicy,
    /// The handler computes a capability resource, so the runtime decides it.
    index_required: bool = false,
    /// One check read this handler together with a configured policy. Only such a
    /// policy may replace a guarded generation.
    checked: bool = false,
};

pub const HandlerPool = struct {
    allocator: std.mem.Allocator,
    config: RuntimeConfig,
    handler_code: []const u8,
    handler_filename: []const u8,
    prepared_eval: bool = false,
    max_size: usize,
    acquire_timeout_ms: u32,
    in_use: std.atomic.Value(usize),
    request_seq: std.atomic.Value(u64),
    exhausted_count: std.atomic.Value(u64),
    /// Release-time arena audit failures. Exposed via getMetrics().
    arena_audit_failures: std.atomic.Value(u64),
    /// Release-time persistent-string-in-arena violations. Exposed via getMetrics().
    persistent_escape_failures: std.atomic.Value(u64),
    /// Runtimes recycled (destroyed, not returned to pool) by policy.
    recycles: std.atomic.Value(u64),
    /// Eager replacement builds at a policy recycle that failed. The slot stays
    /// empty and the next acquire builds on demand. Exposed via getMetrics().
    prebuild_failures: std.atomic.Value(u64),
    /// Handler panics isolated via setjmp recovery. Each quarantines the slot.
    panics: std.atomic.Value(u64),
    /// Requests that exceeded the per-request timeout deadline.
    timeouts: std.atomic.Value(u64),
    /// Contract-derived lifecycle policy. Atomic because live-reload updates it
    /// under generation_lock while request threads read it lock-free.
    pooling_policy: std.atomic.Value(contract_runtime.PoolingPolicy) = std.atomic.Value(contract_runtime.PoolingPolicy).init(.reuse_bounded_by_count),
    pooling_thresholds: contract_runtime.PoolingThresholds = .{},
    pool: zq.LockFreePool,
    cache: zq.BytecodeCache,
    /// Latches to true after a cache deserialize failure so subsequent
    /// requests skip both reads and writes and always recompile from
    /// source. Protects the runtime from looping on a serialize/deserialize
    /// mismatch that is, by definition, only visible on cache hits.
    cache_disabled: std.atomic.Value(bool),
    /// Guards the generation that a runtime build reads: the handler source, the
    /// config, the embedded bytecode, and the policy. Builds share the lock, so they
    /// run in parallel. A reload takes it alone, so no build sees half a swap.
    generation_lock: compat.RwLock,
    /// Bumped by reloadSourceGeneration / installDevPolicyGeneration so idle runtimes rebuild
    /// lazily on their next acquire (under generation_lock) instead of being
    /// torn down from the reload thread while a worker may be executing on them.
    reload_generation: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Pool-owned reference to the immutable capability-policy generation.
    /// HandlerInstance retains its own reference while checked out or idle.
    policy_generation: *RuntimePolicyGeneration,
    next_policy_generation: u64,
    /// Pre-compiled bytecode embedded at build time (from -Dhandler option)
    embedded_bytecode: ?[]const u8,
    /// HandlerInstance-provided dependency bytecodes (from self-extracting binary)
    runtime_dep_bytecodes: ?[]const []const u8,
    /// Shared trace file handle (owned by pool, shared across runtimes)
    trace_file: ?std.c.fd_t,
    /// Mutex protecting concurrent trace file writes
    trace_mutex: ?*zq.trace.TraceMutex,
    /// E2E panic-injection path for testing real panic recovery and slot
    /// quarantine. Set from RuntimeConfig or the ZTTP_DEBUG_PANIC_PATH env
    /// var at init; null in production.
    debug_panic_path: ?[]const u8 = null,

    const Self = @This();

    pub const ResponseHandle = struct {
        response: HttpResponse,
        runtime: *HandlerInstance,
        base_rt: *zq.LockFreePool.Runtime,
        pool: *HandlerPool,
        released: bool = false,

        /// Releasing the runtime resets it, so any `response.body` borrowed from
        /// runtime-managed memory (requires_runtime) is only valid until this
        /// call. The caller must finish sending the body before deinit. That
        /// contract is not expressible in the type system, so harden it in
        /// safety builds by poisoning the borrowed body after release: a
        /// use-after-release then reads obviously-wrong empty bytes instead of
        /// reset runtime memory. Idempotent on repeated deinit, matching
        /// WorkerRuntimeLease.
        pub fn deinit(self: *ResponseHandle) void {
            if (self.released) return;
            self.released = true;
            self.response.deinit();
            self.pool.releaseForRequest(self.base_rt);
            if (@import("builtin").mode.runtimeSafety()) {
                self.response.body = &.{};
                self.response.body_owner = null;
            }
        }
    };

    pub const WorkerRuntimeLease = struct {
        runtime: *HandlerInstance,
        base_rt: *zq.LockFreePool.Runtime,
        pool: *HandlerPool,
        active: bool = true,

        pub fn deinit(self: *WorkerRuntimeLease) void {
            if (!self.active) return;
            self.active = false;
            self.pool.releaseForRequest(self.base_rt);
        }
    };

    pub const InitSource = union(enum) {
        regular: Regular,
        prepared_eval: PreparedEvalSource,

        const Regular = struct {
            code: []const u8,
            embedded_bytecode: ?[]const u8 = null,
            runtime_dep_bytecodes: ?[]const []const u8 = null,
        };
    };

    pub fn init(
        allocator: std.mem.Allocator,
        config: RuntimeConfig,
        handler_code: []const u8,
        handler_filename: []const u8,
        max_size: usize,
        acquire_timeout_ms: u32,
    ) !Self {
        return initWithEmbedded(allocator, config, handler_code, handler_filename, max_size, acquire_timeout_ms, null);
    }

    /// Initialize with optional embedded bytecode (set before prewarm)
    pub fn initWithEmbedded(
        allocator: std.mem.Allocator,
        config: RuntimeConfig,
        handler_code: []const u8,
        handler_filename: []const u8,
        max_size: usize,
        acquire_timeout_ms: u32,
        embedded_bytecode: ?[]const u8,
    ) !Self {
        return initWithEmbeddedAndDeps(allocator, config, handler_code, handler_filename, max_size, acquire_timeout_ms, embedded_bytecode, null);
    }

    /// Initialize with optional embedded bytecode and runtime-provided dependency bytecodes
    pub fn initWithEmbeddedAndDeps(
        allocator: std.mem.Allocator,
        config: RuntimeConfig,
        handler_code: []const u8,
        handler_filename: []const u8,
        max_size: usize,
        acquire_timeout_ms: u32,
        embedded_bytecode: ?[]const u8,
        runtime_dep_bytecodes: ?[]const []const u8,
    ) !Self {
        return initWithSource(allocator, config, .{ .regular = .{
            .code = handler_code,
            .embedded_bytecode = embedded_bytecode,
            .runtime_dep_bytecodes = runtime_dep_bytecodes,
        } }, handler_filename, max_size, acquire_timeout_ms);
    }

    pub fn initPreparedEval(
        allocator: std.mem.Allocator,
        config: RuntimeConfig,
        source: PreparedEvalSource,
        filename: []const u8,
        max_size: usize,
        acquire_timeout_ms: u32,
    ) !Self {
        return initWithSource(allocator, config, .{ .prepared_eval = source }, filename, max_size, acquire_timeout_ms);
    }

    pub fn initWithSource(
        allocator: std.mem.Allocator,
        config: RuntimeConfig,
        source: InitSource,
        handler_filename: []const u8,
        max_size: usize,
        acquire_timeout_ms: u32,
    ) !Self {
        const handler: InitSource.Regular = switch (source) {
            .regular => |regular| regular,
            .prepared_eval => |prepared| blk: {
                if (zq.classifySourcePath(handler_filename) != .virtual_typescript) return error.UnsupportedSourceExtension;
                break :blk .{ .code = prepared.code };
            },
        };
        const source_policy = config.dev_capability_policy orelse embedded_handler.capability_policy;
        const policy_generation = try RuntimePolicyGeneration.create(
            allocator,
            1,
            source_policy,
            config.runtime_policy_index_required or embedded_handler.runtime_policy_index_required,
        );

        var pool = zq.LockFreePool.init(allocator, .{
            .max_size = max_size,
            .arena_config = runtime_config_mod.requestArenaConfig(config),
            .use_request_arena = config.use_request_arena,
        }) catch |err| {
            policy_generation.release();
            return err;
        };

        const rate_store = allocator.create(zq.modules.ratelimit.RateStore) catch |err| {
            pool.deinit();
            policy_generation.release();
            return err;
        };
        rate_store.* = zq.modules.ratelimit.RateStore.init(allocator);

        var installed_config = config;
        installed_config.shared_rate_store = rate_store;
        // The generation owns the policy backing from here on. Keeping the
        // caller's borrowed view in the long-lived config would leave a stale
        // pointer even though capability installation does not read it.
        installed_config.dev_capability_policy = null;

        var self = Self{
            .allocator = allocator,
            .config = installed_config,
            .handler_code = handler.code,
            .handler_filename = handler_filename,
            .prepared_eval = source == .prepared_eval,
            .max_size = max_size,
            .acquire_timeout_ms = acquire_timeout_ms,
            .in_use = std.atomic.Value(usize).init(0),
            .request_seq = std.atomic.Value(u64).init(0),
            .exhausted_count = std.atomic.Value(u64).init(0),
            .arena_audit_failures = std.atomic.Value(u64).init(0),
            .persistent_escape_failures = std.atomic.Value(u64).init(0),
            .recycles = std.atomic.Value(u64).init(0),
            .prebuild_failures = std.atomic.Value(u64).init(0),
            .panics = std.atomic.Value(u64).init(0),
            .timeouts = std.atomic.Value(u64).init(0),
            .pool = pool,
            .cache = zq.BytecodeCache.init(allocator),
            .cache_disabled = std.atomic.Value(bool).init(false),
            .generation_lock = .{},
            .policy_generation = policy_generation,
            .next_policy_generation = 2,
            .embedded_bytecode = handler.embedded_bytecode,
            .runtime_dep_bytecodes = handler.runtime_dep_bytecodes,
            .trace_file = null,
            .trace_mutex = null,
            .debug_panic_path = if (runtime_config_mod.debug_hooks_enabled)
                config.debug_panic_path orelse if (std.c.getenv("ZTTP_DEBUG_PANIC_PATH")) |raw| std.mem.span(raw) else null
            else
                null,
        };
        errdefer self.deinit();

        // Open shared trace file if configured
        if (config.trace_file_path) |trace_path| {
            self.trace_file = openTraceFile(allocator, trace_path) catch |err| {
                std.log.err("Failed to open trace file '{s}': {}", .{ trace_path, err });
                return err;
            };
            const mutex = try allocator.create(zq.trace.TraceMutex);
            mutex.* = .{};
            self.trace_mutex = mutex;
        }

        try self.prewarm();
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.pool.deinit();
        // Every runtime is gone, so no module state points at the shared store.
        if (self.config.shared_rate_store) |store| {
            store.deinitSelf();
            self.allocator.destroy(store);
        }
        self.policy_generation.release();
        self.cache.deinit();
        if (self.trace_file) |fd| std.Io.Threaded.closeFd(fd);
        if (self.trace_mutex) |m| self.allocator.destroy(m);
    }

    /// Hot-swap handler code without restarting the server.
    ///
    /// Updates the handler source, clears the bytecode cache, and invalidates
    /// all idle runtimes so they recompile on next acquire. In-flight requests
    /// continue with the old handler and get the new code on their next cycle.
    ///
    /// `new_code` must be heap-allocated and owned by the caller. The pool
    /// takes a reference but does not free it - the caller manages the
    /// lifetime of both old and new code (keep the previous generation alive
    /// until the next reload cycle to avoid use-after-free on in-flight
    /// runtimes).
    ///
    /// `imports` is the set of local import bytes that the check of `new_code`
    /// read. It swaps with the code, and the caller keeps it alive until the
    /// next reload, like `new_code`. Null reads imports from disk.
    ///
    /// When `dev_policy` is supplied it swaps in the same generation update, so a
    /// new runtime never sees new code with the old dev policy or the reverse. A
    /// guarded generation yields only to a checked policy.
    pub fn reloadSourceGeneration(
        self: *Self,
        new_code: []const u8,
        new_filename: []const u8,
        imports: ?*const ImportSet,
        dev_policy: ?SourcePolicy,
        serving: ?ServingSettings,
    ) !usize {
        self.generation_lock.lock();
        if (self.policy_generation.index != null and !(dev_policy != null and dev_policy.?.checked)) {
            self.generation_lock.unlock();
            return error.GuardedGenerationSwapRefused;
        }

        var candidate: ?*RuntimePolicyGeneration = null;
        if (dev_policy) |incoming| {
            candidate = RuntimePolicyGeneration.create(
                self.allocator,
                self.next_policy_generation,
                incoming.policy,
                incoming.index_required,
            ) catch |err| {
                self.generation_lock.unlock();
                return err;
            };
        }

        self.handler_code = new_code;
        self.handler_filename = new_filename;
        self.prepared_eval = false;
        self.config.imports = imports;
        if (serving) |settings| self.applyServingSettingsLocked(settings);
        self.cache.clear();
        self.embedded_bytecode = null;
        const previous_policy = if (candidate) |generation| blk: {
            const previous = self.policy_generation;
            self.policy_generation = generation;
            self.next_policy_generation += 1;
            break :blk previous;
        } else null;

        _ = self.reload_generation.fetchAdd(1, .acq_rel);
        self.generation_lock.unlock();
        if (previous_policy) |generation| generation.release();

        // Bump the reload generation rather than tearing idle runtimes down from
        // this (watcher) thread: a worker may have just CAS-acquired a slot and
        // be executing on its user_data, so freeing it here is a use-after-free /
        // double-free. ensureRuntime rebuilds any runtime whose generation lags,
        // under generation_lock, on its next acquire. In-flight requests
        // finish on the old generation. We count currently-idle runtimes purely
        // for the caller's log line.
        var invalidated: usize = 0;
        for (self.pool.slots) |*slot| {
            if (slot.load(.acquire) != null) invalidated += 1;
        }

        return invalidated;
    }

    /// Dev/serve live path only: pin a contract-derived capability policy onto
    /// an immutable pool generation and invalidate idle runtimes so they
    /// re-create enforcing it. Checked-out runtimes retain the prior generation
    /// until release.
    pub fn installDevPolicyGeneration(
        self: *Self,
        incoming: SourcePolicy,
        serving: ?ServingSettings,
    ) !void {
        self.generation_lock.lock();
        if (self.policy_generation.index != null and !incoming.checked) {
            self.generation_lock.unlock();
            return error.GuardedGenerationSwapRefused;
        }
        const candidate = RuntimePolicyGeneration.create(
            self.allocator,
            self.next_policy_generation,
            incoming.policy,
            incoming.index_required,
        ) catch |err| {
            self.generation_lock.unlock();
            return err;
        };
        const previous = self.policy_generation;
        self.policy_generation = candidate;
        if (serving) |settings| self.applyServingSettingsLocked(settings);
        self.next_policy_generation += 1;
        _ = self.reload_generation.fetchAdd(1, .acq_rel);
        self.generation_lock.unlock();
        previous.release();

        // Same rationale as reloadSourceGeneration: bump the generation so idle runtimes
        // rebuild lazily (reading the new config) under generation_lock on
        // their next acquire, instead of being freed from this thread underneath
        // an in-flight request.
    }

    fn nextRequestId(self: *Self) u64 {
        return if (builtin.mode == .debug) self.request_seq.fetchAdd(1, .acq_rel) + 1 else 0;
    }

    /// Acquire and pin a runtime to the current worker thread.
    /// Caller must release it with lease.deinit().
    pub fn acquireWorkerRuntime(self: *Self) !WorkerRuntimeLease {
        const base_rt = try self.acquireForRequest();
        errdefer self.releaseForRequest(base_rt);
        const rt = try self.ensureRuntime(base_rt);
        return .{
            .runtime = rt,
            .base_rt = base_rt,
            .pool = self,
        };
    }

    /// Execute handler with a request (acquire, run, release)
    pub fn executeHandler(self: *Self, request: HttpRequestView) !HttpResponse {
        return self.invokeHandler(false, request, null);
    }

    /// Execute handler and return a response handle that borrows JS strings.
    /// Caller must call handle.deinit() after sending the response.
    pub fn executeHandlerBorrowed(self: *Self, request: HttpRequestView) !ResponseHandle {
        return self.executeHandlerBorrowedCapturingFault(request, null);
    }

    /// Same as `executeHandlerBorrowed`, but on a type-fault error it copies the
    /// runtime's resolved fault location into `fault_out` before the runtime is
    /// released. The server's 500 site builds its body after release, so the
    /// value has to leave the runtime here or not at all.
    pub fn executeHandlerBorrowedCapturingFault(
        self: *Self,
        request: HttpRequestView,
        fault_out: ?*?zq.bytecode.LineEntry,
    ) !ResponseHandle {
        return self.invokeHandler(true, request, fault_out);
    }

    fn invokeHandler(
        self: *Self,
        comptime borrowed: bool,
        request: HttpRequestView,
        fault_out: ?*?zq.bytecode.LineEntry,
    ) anyerror!(if (borrowed) ResponseHandle else HttpResponse) {
        const request_id = self.nextRequestId();
        const base_rt = try self.acquireForRequest();
        var slot_disposed = false;
        errdefer if (borrowed and !slot_disposed) self.releaseForRequest(base_rt);
        defer if (!borrowed and !slot_disposed) self.releaseForRequest(base_rt);

        var attempt: u8 = 0;
        var last_err: ?anyerror = null;
        while (attempt < 2) : (attempt += 1) {
            const rt = try self.ensureRuntime(base_rt);
            var response = self.callHandlerGuarded(rt, request, request_id, borrowed) catch |err| {
                if (fault_out) |out| out.* = rt.last_fault_location;
                if (err == error.HandlerPanicked) {
                    slot_disposed = true;
                    self.quarantineSlot(base_rt);
                    return err;
                }
                if (err == error.RequestTimeout) {
                    _ = self.timeouts.fetchAdd(1, .monotonic);
                    std.log.warn("Handler timed out after {d}ms, invalidating runtime", .{self.config.request_timeout_ms});
                    slot_disposed = true;
                    self.recycleSlot(base_rt);
                    return err;
                }
                if (isHandlerInvalid(err)) {
                    std.log.warn("Handler invalid, rebuilding runtime (err={})", .{err});
                    self.invalidateRuntime(base_rt);
                    last_err = err;
                    continue;
                }
                return err;
            };
            if (borrowed) {
                return .{
                    .response = response,
                    .runtime = rt,
                    .base_rt = base_rt,
                    .pool = self,
                };
            } else {
                if (!rt.owns_resources) response.assertDetachedFromRuntime();
                // Clone before releasing the slot, which can destroy its arena.
                defer response.deinit();
                return try response.cloneDetached(self.allocator);
            }
        }
        return last_err orelse error.HandlerNotCallable;
    }

    pub fn getInUse(self: *const Self) usize {
        return self.in_use.load(.acquire);
    }

    /// Context for parallel prewarm workers
    const PrewarmCtx = struct {
        pool: *HandlerPool,
        base_rt: *zq.LockFreePool.Runtime,
        success: std.atomic.Value(bool),
    };

    fn prewarm(self: *Self) !void {
        const prewarm_count = @min(@as(usize, 2), self.max_size);
        if (prewarm_count == 0) return;

        // Acquire and hold all distinct slots before releasing so each
        // prewarm iteration initializes a separate runtime instead of
        // re-acquiring the same slot repeatedly.
        var acquired: [2]*zq.LockFreePool.Runtime = undefined;
        var acquired_count: usize = 0;
        defer {
            for (acquired[0..acquired_count]) |rt| self.pool.release(rt);
        }
        for (0..prewarm_count) |_| {
            const base_rt = try self.pool.acquire();
            acquired[acquired_count] = base_rt;
            acquired_count += 1;
        }

        // Single runtime or test mode - sequential prewarm
        // (test allocators aren't thread-safe)
        if (prewarm_count <= 1 or builtin.is_test) {
            for (acquired[0..acquired_count]) |base_rt| {
                _ = try self.ensureRuntime(base_rt);
            }
            return;
        }

        // Parallel prewarm for multiple runtimes (production only)
        var contexts: [2]PrewarmCtx = undefined;
        var threads: [2]?std.Thread = @as([2]?std.Thread, @splat(null));

        // Spawn workers
        for (0..prewarm_count) |i| {
            contexts[i] = .{
                .pool = self,
                .base_rt = acquired[i],
                .success = std.atomic.Value(bool).init(false),
            };
            threads[i] = std.Thread.spawn(.{}, prewarmWorker, .{&contexts[i]}) catch null;
        }

        // Join all workers
        var success_count: usize = 0;
        for (0..prewarm_count) |i| {
            if (threads[i]) |t| {
                t.join();
                if (contexts[i].success.load(.acquire)) success_count += 1;
            }
        }

        // Require at least one successful prewarm
        if (success_count == 0) return error.PrewarmFailed;
    }

    fn prewarmWorker(ctx: *PrewarmCtx) void {
        _ = ctx.pool.ensureRuntime(ctx.base_rt) catch return;
        ctx.success.store(true, .release);
    }

    fn acquireForRequest(self: *Self) !*zq.LockFreePool.Runtime {
        var wait_timer: ?compat.Timer = null;
        const timeout_ns: u64 = @as(u64, self.acquire_timeout_ms) * std.time.ns_per_ms;

        // Adaptive backoff parameters:
        // Phase 1: Spin without sleep (10 iterations)
        // Phase 2: Sleep starting at 10us, cap at 1ms (faster than 50us-5ms)
        // The configured acquire_timeout_ms is the sole wait bound: a nonzero
        // timeout fails only once elapsed time reaches it, a zero timeout fails
        // fast below. There is deliberately no separate retry-count circuit
        // breaker: it would cut waits short of the configured timeout under
        // contention.
        const spin_iterations: u32 = 10;
        const initial_backoff_ns: u64 = 10 * std.time.ns_per_us;
        const max_backoff_ns: u64 = 1 * std.time.ns_per_ms;

        var retry_count: u32 = 0;
        var backoff_ns: u64 = initial_backoff_ns;

        while (true) {
            if (self.max_size != 0) {
                // Use CAS loop to atomically check-and-increment only if under limit.
                // This prevents the race where multiple threads temporarily exceed max_size.
                var current = self.in_use.load(.acquire);
                var acquired = false;
                while (current < self.max_size) {
                    if (self.in_use.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |actual| {
                        // CAS failed - another thread modified in_use, retry with actual value
                        current = actual;
                        continue;
                    }
                    // CAS succeeded - we atomically incremented and are under limit
                    acquired = true;
                    break;
                }
                if (acquired) break;

                // At capacity - proceed to retry/backoff logic. Saturate so a
                // long but legitimate wait cannot overflow the counter; past the
                // spin phase its only roles are the phase gate and the jitter seed.
                retry_count +|= 1;

                // Check timeout first
                if (self.acquire_timeout_ms == 0) {
                    _ = self.exhausted_count.fetchAdd(1, .monotonic);
                    return error.PoolExhausted;
                }

                if (wait_timer == null) {
                    wait_timer = compat.Timer.start() catch null;
                    // Without a monotonic clock we cannot enforce
                    // acquire_timeout_ms. Fail closed rather than spin forever:
                    // the elapsed-time check below is the only loop bound, so a null
                    // timer would otherwise never terminate the wait.
                    if (wait_timer == null) {
                        _ = self.exhausted_count.fetchAdd(1, .monotonic);
                        return error.PoolExhausted;
                    }
                }
                if (wait_timer) |*t| {
                    const elapsed = t.read();
                    if (elapsed >= timeout_ns) {
                        _ = self.exhausted_count.fetchAdd(1, .monotonic);
                        return error.PoolExhausted;
                    }
                }

                // Phase 1: Spin without sleep for brief contention
                if (retry_count <= spin_iterations) {
                    std.atomic.spinLoopHint();
                    continue;
                }

                // Phase 2: Sleep with jitter to prevent thundering herd
                // Use thread-unique seed: stack address differs per thread
                const jitter_range = backoff_ns / 4;
                const jitter = if (jitter_range > 0) blk: {
                    const thread_seed = @intFromPtr(&retry_count);
                    const combined = @as(u128, retry_count) * 7919 + @as(u128, thread_seed);
                    break :blk @as(u64, @truncate(combined % (jitter_range * 2)));
                } else 0;
                const sleep_ns = backoff_ns -| jitter_range + jitter;
                const ts = std.c.timespec{
                    .sec = @intCast(sleep_ns / std.time.ns_per_s),
                    .nsec = @intCast(sleep_ns % std.time.ns_per_s),
                };
                _ = std.c.nanosleep(&ts, null);
                backoff_ns = @min(backoff_ns * 2, max_backoff_ns);
                continue;
            } else {
                // No limit - monotonic is sufficient for the in-use counter.
                _ = self.in_use.fetchAdd(1, .monotonic);
                break;
            }
        }

        const rt = self.pool.acquire() catch |err| {
            _ = self.in_use.fetchSub(1, .release);
            return err;
        };

        // TTL-based pooling is the only consumer of first_use_ns, so skip
        // the clock read for every other policy.
        if (self.getPoolingPolicy() == .reuse_bounded_by_ttl and rt.first_use_ns == null) {
            rt.first_use_ns = compat.realtimeNowNs() catch 0;
        }

        return rt;
    }

    pub fn getPoolingPolicy(self: *const Self) contract_runtime.PoolingPolicy {
        return self.pooling_policy.load(.acquire);
    }

    pub fn setPoolingPolicy(self: *Self, policy: contract_runtime.PoolingPolicy) void {
        self.pooling_policy.store(policy, .release);
    }

    /// Metadata-only embedding updates must also retire warmed fault facts.
    pub fn setServingSettings(self: *Self, settings: ServingSettings) void {
        self.generation_lock.lock();
        defer self.generation_lock.unlock();
        const proof_changed = !std.meta.eql(self.config.handler_proof, settings.handler_proof);
        self.applyServingSettingsLocked(settings);
        if (proof_changed) _ = self.reload_generation.fetchAdd(1, .acq_rel);
    }

    fn applyServingSettingsLocked(self: *Self, settings: ServingSettings) void {
        self.config.handler_proof = settings.handler_proof;
        self.pooling_policy.store(settings.pooling_policy, .release);
    }

    fn emitRuntimeEvent(kind: zq.security_events.SecurityEventKind, detail: []const u8) void {
        zq.security_events.emitGlobal(
            zq.security_events.SecurityEvent.init(kind, "runtime", detail),
        );
    }

    /// Build the replacement for a runtime that a policy recycle just dropped, so the
    /// next request finds a ready runtime. The replacement is built fresh by
    /// `createRuntime` and `ensureRuntime`: no state passes from the dropped runtime.
    /// `release` counts one request on it, so it recycles after `max_requests - 1`
    /// real requests; `prewarm` has the same effect. On failure the slot stays empty
    /// and the next acquire builds on demand, which reports the error to its request.
    fn prebuildReplacement(self: *Self) void {
        const fresh = self.pool.createRuntime() catch |err| {
            _ = self.prebuild_failures.fetchAdd(1, .monotonic);
            std.log.warn("eager runtime build failed: {s}", .{@errorName(err)});
            return;
        };
        _ = self.ensureRuntime(fresh) catch |err| {
            _ = self.prebuild_failures.fetchAdd(1, .monotonic);
            std.log.warn("eager handler load failed: {s}", .{@errorName(err)});
            self.pool.dropRuntime(fresh);
            return;
        };
        self.pool.release(fresh);
    }

    fn releaseForRequest(self: *Self, rt: *zq.LockFreePool.Runtime) void {
        // Read before dropRuntime frees `rt`. A slot whose build failed in
        // ensureRuntime also reaches here, and it must not be built a second time.
        const was_built = rt.user_data != null;
        if (rt.user_data) |ptr| {
            const runtime: *HandlerInstance = @ptrCast(@alignCast(ptr));
            runtime.prepareForPoolRelease();
        }

        // Sandbox audit runs only under runtime safety; a failed audit
        // forces recycle regardless of policy. The `comptime` guard lets
        // ReleaseFast drop both checks entirely.
        var audit_poisoned = false;
        if (comptime @import("builtin").mode.runtimeSafety()) {
            rt.assertPersistentStringsOutsideArena() catch {
                _ = self.persistent_escape_failures.fetchAdd(1, .monotonic);
                std.log.err("sandbox: persistent string escaped into request arena", .{});
                emitRuntimeEvent(.persistent_string_escape, "persistent string escaped into request arena");
                audit_poisoned = true;
            };

            _ = rt.auditAndResetArena() catch {
                _ = self.arena_audit_failures.fetchAdd(1, .monotonic);
                std.log.err("sandbox: request arena audit failed", .{});
                emitRuntimeEvent(.arena_audit_failure, "post-reset arena state was non-zero");
                audit_poisoned = true;
            };
        }

        // request_count still reflects completed-BEFORE-this-one, so add
        // one when comparing against the policy threshold.
        const request_count_after: u64 = rt.request_count + 1;
        const policy_recycle = switch (self.getPoolingPolicy()) {
            .reuse_unbounded => rt.ctx.atoms.count() >= self.pooling_thresholds.max_dynamic_atoms or
                (if (rt.ctx.hidden_class_pool) |classes| classes.count >= self.pooling_thresholds.max_hidden_classes else false),
            .ephemeral => true,
            .reuse_bounded_by_count => request_count_after >= self.pooling_thresholds.max_requests,
            .reuse_bounded_by_ttl => blk: {
                const first = rt.first_use_ns orelse break :blk false;
                const now = compat.realtimeNowNs() catch break :blk false;
                break :blk now -| first >= self.pooling_thresholds.ttl_ns;
            },
        };

        if (audit_poisoned or policy_recycle) {
            _ = self.recycles.fetchAdd(1, .monotonic);
            self.pool.dropRuntime(rt);
            // Build before the in_use decrement: this worker still holds the slot's
            // capacity, and Server.shutdown, which drains getInUse(), waits for the build.
            // A failed audit keeps the on-demand rebuild.
            if (policy_recycle and !audit_poisoned and was_built) self.prebuildReplacement();
            _ = self.in_use.fetchSub(1, .release);
            return;
        }

        self.pool.release(rt);
        _ = self.in_use.fetchSub(1, .release);
    }

    pub fn getMetrics(self: *Self) struct {
        requests: u64,
        exhausted: u64,
        arena_audit_failures: u64,
        persistent_escape_failures: u64,
        recycles: u64,
        prebuild_failures: u64,
        panics: u64,
        timeouts: u64,
        pooling_policy: contract_runtime.PoolingPolicy,
    } {
        return .{
            .requests = self.request_seq.load(.acquire),
            .exhausted = self.exhausted_count.load(.acquire),
            .arena_audit_failures = self.arena_audit_failures.load(.acquire),
            .persistent_escape_failures = self.persistent_escape_failures.load(.acquire),
            .recycles = self.recycles.load(.acquire),
            .prebuild_failures = self.prebuild_failures.load(.acquire),
            .panics = self.panics.load(.acquire),
            .timeouts = self.timeouts.load(.acquire),
            .pooling_policy = self.getPoolingPolicy(),
        };
    }

    fn isHandlerInvalid(err: anyerror) bool {
        return err == error.HandlerNotCallable or err == error.NoHandler or err == error.NotCallable;
    }

    fn invalidateRuntime(self: *Self, base_rt: *zq.LockFreePool.Runtime) void {
        if (base_rt.user_data != null) {
            runtimeUserDeinit(base_rt, self.allocator);
        }
    }

    /// Panic path only: destroy the whole base slot without running release-time
    /// audits or prepareForPoolRelease - the runtime heap may be mid-mutation.
    /// LockFreePool.dropRuntime destroys the slot's context and arena; the next acquire
    /// builds a fresh runtime via ensureRuntime.
    fn quarantineSlot(self: *Self, base_rt: *zq.LockFreePool.Runtime) void {
        _ = self.panics.fetchAdd(1, .monotonic);
        self.recycleSlot(base_rt);
    }

    fn recycleSlot(self: *Self, base_rt: *zq.LockFreePool.Runtime) void {
        _ = self.recycles.fetchAdd(1, .monotonic);
        self.pool.dropRuntime(base_rt);
        _ = self.in_use.fetchSub(1, .release);
    }

    fn recycleLeasedRuntime(self: *Self, lease: *WorkerRuntimeLease) void {
        if (!lease.active) return;
        self.recycleSlot(lease.base_rt);
        lease.active = false;
    }

    fn quarantineLeasedRuntime(self: *Self, lease: *WorkerRuntimeLease) void {
        if (!lease.active) return;
        _ = self.panics.fetchAdd(1, .monotonic);
        self.recycleLeasedRuntime(lease);
    }

    /// Run one handler invocation under panic recovery and the per-request
    /// deadline. MUST remain noinline and minimal: after the second setjmp return,
    /// only `frame` (address-taken) remains valid; `rt` must not be touched on
    /// the panic path.
    noinline fn callHandlerGuarded(
        self: *Self,
        rt: *HandlerInstance,
        request: HttpRequestView,
        request_id: u64,
        comptime borrowed: bool,
    ) !HttpResponse {
        var frame: panic_recovery.Frame = undefined;
        if (panic_recovery.setjmpFn(&frame.jb) != 0) {
            // Handler panicked. Defers in the skipped zruntime frames did NOT run.
            if (!builtin.is_test) {
                std.log.err("handler panicked (isolated): {s}", .{frame.message()});
            }
            return error.HandlerPanicked;
        }
        panic_recovery.arm(&frame);
        defer panic_recovery.disarm();

        if (comptime runtime_config_mod.debug_hooks_enabled) {
            if (self.debug_panic_path) |pp| {
                const effective_path = if (request.path.len > 0) request.path else request.url;
                if (std.mem.eql(u8, effective_path, pp)) {
                    // In Zig's default test runner root, `@panic` dispatches to
                    // test_runner.zig's defaultPanic instead of panic_recovery.
                    // Calling handlePanic directly in tests exercises the same
                    // setjmp/longjmp unwind and slot-quarantine path without
                    // crashing the test harness; binaries still invoke `@panic`.
                    if (comptime builtin.is_test) {
                        panic_recovery.handlePanic("zttp_debug_panic_path", null);
                    } else {
                        @panic("zttp_debug_panic_path");
                    }
                }
            }
        }

        rt.armRequestDeadline();
        const result = if (borrowed)
            rt.executeHandlerBorrowedWithId(request, request_id)
        else
            rt.executeHandlerWithId(request, request_id);
        const response = result catch |err| {
            rt.clearRequestDeadline();
            return err;
        };
        rt.clearRequestDeadline();
        return response;
    }

    fn ensureRuntime(self: *Self, base_rt: *zq.LockFreePool.Runtime) !*HandlerInstance {
        const cur_gen = self.reload_generation.load(.acquire);
        if (base_rt.user_data) |ptr| {
            const rt: *HandlerInstance = @ptrCast(@alignCast(ptr));
            // Fresh runtime: fast path. A stale one (a reload/egress swap bumped
            // the generation while it was idle) falls through to rebuild below.
            if (rt.pool_generation == cur_gen) return rt;
        }

        self.generation_lock.lockShared();
        defer self.generation_lock.unlockShared();

        // Re-read under the lock; only the owning (acquiring) worker reaches here
        // for this base_rt, so the stale teardown cannot race an in-flight request.
        const gen = self.reload_generation.load(.acquire);
        if (base_rt.user_data) |ptr| {
            const rt: *HandlerInstance = @ptrCast(@alignCast(ptr));
            if (rt.pool_generation == gen) return rt;
            // Stale: tear down the old generation's runtime before rebuilding so
            // it picks up the new handler code / egress policy.
            runtimeUserDeinit(base_rt, self.allocator);
        }

        const rt = try HandlerInstance.initFromPool(
            base_rt,
            self.config,
            self.policy_generation,
        );
        rt.pool_generation = gen;
        errdefer rt.deinit();

        // Inject shared trace file/mutex from pool
        if (self.trace_file != null and self.trace_mutex != null) {
            rt.request_trace.trace_file = self.trace_file;
            rt.request_trace.trace_mutex = self.trace_mutex;
        }

        try self.loadHandlerCached(rt);
        base_rt.assertPersistentStringsOutsideArena() catch |err| switch (err) {
            error.PersistentStringEscapedIntoArena => {
                std.log.err("sandbox: persistent string escaped into request arena during handler load", .{});
                return error.PersistentStringEscapedIntoArena;
            },
        };

        base_rt.user_data = rt;
        base_rt.user_deinit = runtimeUserDeinit;
        return rt;
    }

    fn loadHandlerCached(self: *Self, rt: *HandlerInstance) !void {
        // Detach the request arena during handler loading.
        // Handler function objects must use persistent allocation so they survive
        // arena resets between requests. Without this, closures or function objects
        // could reference arena-allocated memory that gets invalidated.
        const saved_arena = rt.ctx.request_arena;
        rt.ctx.request_arena = null;
        defer {
            rt.ctx.request_arena = saved_arena;
        }

        // Fast path: use embedded bytecode if available (precompiled at build time)
        if (self.embedded_bytecode) |entry_bytecode| {
            // Load dependency modules first
            if (self.runtime_dep_bytecodes) |deps| {
                // HandlerInstance-provided deps (self-extracting binary)
                for (deps) |dep_data| {
                    try rt.loadFromCachedBytecodeNoHandler(dep_data);
                }
            } else if (embedded_handler.dep_count > 0) {
                // Compile-time embedded deps
                for (embedded_handler.dep_bytecodes[0..embedded_handler.dep_count]) |dep_data| {
                    try rt.loadFromCachedBytecodeNoHandler(dep_data);
                }
            }
            // Unlike the dev-cache path below, there is no handler source to
            // recompile from here: for both build-time-embedded and
            // self-extracting-binary bytecode, self.handler_code is a "" placeholder
            // (see server.zig's ServerConfig.handler switch), not real source. A
            // corrupted/version-skewed payload can only be failed cleanly, not
            // recovered from. Log for operator visibility and let the error
            // propagate; callers up the stack (executeHandler/executeHandlerBorrowed)
            // already turn this into a clean per-request 500 instead of a crash.
            rt.loadFromCachedBytecode(entry_bytecode) catch |err| {
                if (!builtin.is_test) {
                    std.log.err(
                        "embedded bytecode deserialize failed for {s}: {}; no source available to recompile, failing handler load",
                        .{ self.handler_filename, err },
                    );
                }
                return err;
            };
            return;
        }

        // Fallback: runtime compilation (for development without -Dhandler)
        const key = zq.sourceCacheKey(self.handler_code, self.handler_filename);

        // `getRawAlloc` returns an owned copy taken under the cache's shared
        // lock so deserialization is immune to concurrent eviction or clear().
        var slow_path_recovered = false;
        if (!self.cache_disabled.load(.monotonic)) {
            if (try self.cache.getRawAlloc(self.allocator, key)) |cached_data| {
                defer self.allocator.free(cached_data);
                rt.loadFromCachedBytecode(cached_data) catch |err| {
                    std.log.warn(
                        "bytecode cache deserialize failed for {s}: {}; recompiling from source",
                        .{ self.handler_filename, err },
                    );
                    self.cache_disabled.store(true, .monotonic);
                    self.cache.clear();
                    slow_path_recovered = true;
                };
                if (!slow_path_recovered) return;
            }
        }

        // Cache miss: parse and compile. Builds that miss at the same time each
        // compile the same source.
        const serialized = if (self.prepared_eval)
            try rt.loadPreparedEvalWithCachingAlloc(.{ .code = self.handler_code }, self.handler_filename, self.allocator)
        else
            try rt.loadCodeWithCachingAlloc(self.handler_code, self.handler_filename, self.allocator);
        defer if (serialized) |data| self.allocator.free(data);

        // Store in cache for future hits, but only while caching is healthy.
        // Once cache_disabled latches, every request recompiles in-process.
        if (!self.cache_disabled.load(.monotonic)) {
            if (serialized) |data| {
                if (!self.cache.contains(key)) {
                    self.cache.putRaw(key, data) catch |err| {
                        std.log.warn("Bytecode cache insert failed: {}", .{err});
                    };
                }
            }
        }
    }

    fn runtimeUserDeinit(base_rt: *zq.LockFreePool.Runtime, allocator: std.mem.Allocator) void {
        _ = allocator;
        if (base_rt.user_data) |ptr| {
            const rt: *HandlerInstance = @ptrCast(@alignCast(ptr));
            rt.deinit();
            base_rt.user_data = null;
            base_rt.user_deinit = null;
        }
    }
};

const testing = std.testing;

test "WorkerRuntimeLease deinit is a no-op after quarantine" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1,
        0,
    );
    defer pool.deinit();

    var lease = try pool.acquireWorkerRuntime();
    try testing.expectEqual(@as(usize, 1), pool.getInUse());

    pool.quarantineLeasedRuntime(&lease);
    try testing.expectEqual(@as(usize, 0), pool.getInUse());
    try testing.expect(!lease.active);
    // A quarantine keeps the on-demand rebuild: no eager replacement.
    try testing.expectEqual(@as(usize, 0), pool.pool.getAvailable());
    try testing.expectEqual(@as(u64, 0), pool.getMetrics().prebuild_failures);

    lease.deinit();
    try testing.expectEqual(@as(usize, 0), pool.getInUse());

    var replacement = try pool.acquireWorkerRuntime();
    defer replacement.deinit();
    try testing.expectEqual(@as(usize, 1), pool.getInUse());

    const metrics = pool.getMetrics();
    try testing.expectEqual(@as(u64, 1), metrics.panics);
    try testing.expectEqual(@as(u64, 1), metrics.recycles);
}

test "a policy recycle leaves a built runtime in the pool" {
    const allocator = std.testing.allocator;
    var pool = try HandlerPool.init(allocator, .{}, "function handler(req: Request): Response { return Response.text('ok'); }", "<runtime-pool-test>", 1, 0);
    defer pool.deinit();
    try testing.expectEqual(contract_runtime.PoolingPolicy.reuse_bounded_by_count, pool.getPoolingPolicy());
    pool.pooling_thresholds.max_requests = 3;

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    // Prewarm already counted one request, so the slot recycles within max_requests requests.
    var served: usize = 0;
    while (pool.getMetrics().recycles == 0 and served < 3) : (served += 1) {
        var response = try pool.executeHandler(request.asView());
        response.deinit();
    }
    const metrics = pool.getMetrics();
    try testing.expectEqual(@as(u64, 1), metrics.recycles);
    try testing.expectEqual(@as(u64, 0), metrics.prebuild_failures);
    try testing.expectEqual(@as(usize, 1), pool.pool.getAvailable());
    try testing.expectEqual(@as(usize, 1), pool.pool.getSize());
    try testing.expectEqual(@as(usize, 0), pool.getInUse());
    const pooled = pool.pool.slots[0].load(.acquire) orelse return error.TestExpectedPooledRuntime;
    try testing.expect(pooled.user_data != null);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();
    try testing.expectEqualStrings("ok", response.body);
    try testing.expectEqual(@as(usize, 1), pool.pool.getSize());
    try testing.expectEqual(@as(u64, 1), pool.getMetrics().recycles);
}

test "a failed handler build does not prebuild" {
    const allocator = std.testing.allocator;
    var pool = try HandlerPool.init(allocator, .{}, "function handler(req: Request): Response { return Response.text('ok'); }", "<runtime-pool-test>", 1, 0);
    defer pool.deinit();
    pool.setPoolingPolicy(.ephemeral);
    // HandlerPool.init prewarms, so switch to source that fails to load afterwards.
    _ = try pool.reloadSourceGeneration("function handler(req: Request): Response { return ; ", "<broken>", null, null, null);

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    for (0..2) |_| {
        if (pool.executeHandler(request.asView())) |ok| {
            var response = ok;
            response.deinit();
            return error.TestExpectedHandlerLoadFailure;
        } else |_| {}
        try testing.expectEqual(@as(usize, 0), pool.pool.getAvailable());
        try testing.expectEqual(@as(usize, 0), pool.getInUse());
    }
    try testing.expectEqual(@as(u64, 0), pool.getMetrics().prebuild_failures);
}

test "acquireForRequest waits out contention up to the timeout, not a retry cap" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1, // single slot: the second acquire must wait for a release
        10_000, // 10s acquire timeout: far longer than the release delay below
    );
    defer pool.deinit();

    // Occupy the only slot.
    const rt1 = try pool.acquireForRequest();
    try testing.expectEqual(@as(usize, 1), pool.getInUse());

    // Release rt1 after ~250ms, far below the 10s timeout. The acquire keeps
    // waiting until the slot frees and has no retry cap.
    const Releaser = struct {
        pool: *HandlerPool,
        rt: *zq.LockFreePool.Runtime,
        fn run(ctx: *@This()) void {
            const ts = std.c.timespec{ .sec = 0, .nsec = @intCast(250 * std.time.ns_per_ms) };
            _ = std.c.nanosleep(&ts, null);
            ctx.pool.releaseForRequest(ctx.rt);
        }
    };
    var ctx = Releaser{ .pool = &pool, .rt = rt1 };
    const releaser = try std.Thread.spawn(.{}, Releaser.run, .{&ctx});
    defer releaser.join();

    // Must succeed (the contended wait outlasts the retry cap) rather than
    // returning error.PoolExhausted.
    const rt2 = try pool.acquireForRequest();
    defer pool.releaseForRequest(rt2);
    try testing.expectEqual(@as(usize, 1), pool.getInUse());
}

test "acquireForRequest with timeout 0 fails fast and records exhaustion" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1, // single slot
        0, // timeout 0: must fail immediately when at capacity, no waiting
    );
    defer pool.deinit();

    const rt1 = try pool.acquireForRequest();
    defer pool.releaseForRequest(rt1);
    try testing.expectEqual(@as(usize, 1), pool.getInUse());

    try testing.expectError(error.PoolExhausted, pool.acquireForRequest());
    try testing.expectEqual(@as(u64, 1), pool.getMetrics().exhausted);
}

test "reuse_unbounded runtime recycles once its dynamic atom count reaches the threshold" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1,
        0,
    );
    defer pool.deinit();
    pool.setPoolingPolicy(.reuse_unbounded);

    const rt1 = try pool.acquireForRequest();
    const baseline = rt1.ctx.atoms.count();
    // Force a low ceiling so the test only has to intern a handful of atoms
    // (not the full 65,534 hard cap) to cross it.
    pool.pooling_thresholds.max_dynamic_atoms = @intCast(baseline + 3);

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const name = try allocator.print("dyn_atom_{d}", .{i});
        defer allocator.free(name);
        _ = try rt1.ctx.atoms.intern(name);
    }
    try testing.expect(rt1.ctx.atoms.count() >= pool.pooling_thresholds.max_dynamic_atoms);

    pool.releaseForRequest(rt1);
    try testing.expectEqual(@as(u64, 1), pool.getMetrics().recycles);
}

test "reuse_unbounded recycles layout permutations without growing atoms" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1,
        0,
    );
    defer pool.deinit();
    pool.setPoolingPolicy(.reuse_unbounded);
    const rt = try pool.acquireForRequest();
    const layouts = rt.ctx.hidden_class_pool.?;
    var names: [6]zq.Atom = undefined;
    for (&names, 0..) |*name, index| {
        const text = try allocator.print("layout_permutation_{d}", .{index});
        defer allocator.free(text);
        name.* = try rt.ctx.atoms.intern(text);
    }
    const baseline_atoms = rt.ctx.atoms.count();
    const baseline_classes = layouts.count;
    const permutations = struct {
        fn add(classes: *zq.HiddenClassPool, from: zq.HiddenClassIndex, atoms: []const zq.Atom, used: u8) !void {
            for (atoms, 0..) |name, index| {
                const bit = @as(u8, 1) << @as(u3, @intCast(index));
                if (used & bit != 0) continue;
                const next = try classes.addProperty(from, name);
                try add(classes, next, atoms, used | bit);
            }
        }
    };
    try permutations.add(layouts, layouts.getEmptyClass(), &names, 0);
    try testing.expectEqual(baseline_atoms, rt.ctx.atoms.count());
    try testing.expectEqual(baseline_classes + 1956, layouts.count);
    var soa_bytes: usize = 0;
    inline for (.{ layouts.property_counts, layouts.properties_starts, layouts.prototype_indices, layouts.sorted_starts, layouts.property_names, layouts.property_offsets, layouts.property_flags, layouts.sorted_property_names, layouts.sorted_property_offsets }) |list| {
        soa_bytes += list.capacity * @sizeOf(@TypeOf(list.items[0]));
    }
    std.debug.print("[layout-retention] classes={d} soa_capacity_bytes={d} transition_capacity={d} atoms={d}\n", .{ layouts.count, soa_bytes, layouts.transition_map.capacity(), baseline_atoms });
    // Cross the measured class boundary while the independent atom limit stays clear.
    pool.pooling_thresholds.max_hidden_classes = layouts.count;
    try testing.expect(baseline_atoms < pool.pooling_thresholds.max_dynamic_atoms);
    pool.releaseForRequest(rt);
    try testing.expectEqual(@as(u64, 1), pool.getMetrics().recycles);
    const fresh = try pool.acquireForRequest();
    defer pool.releaseForRequest(fresh);
    try testing.expect(fresh.ctx.hidden_class_pool.?.count < pool.pooling_thresholds.max_hidden_classes);
}

test "reuse_unbounded runtime under the atom threshold is not recycled" {
    const allocator = std.heap.c_allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('ok'); }",
        "<runtime-pool-test>",
        1,
        0,
    );
    defer pool.deinit();
    pool.setPoolingPolicy(.reuse_unbounded);

    const rt1 = try pool.acquireForRequest();
    const baseline = rt1.ctx.atoms.count();
    pool.pooling_thresholds.max_dynamic_atoms = @intCast(baseline + 100);

    const name = try allocator.dupe(u8, "dyn_atom_under_threshold");
    defer allocator.free(name);
    _ = try rt1.ctx.atoms.intern(name);
    try testing.expect(rt1.ctx.atoms.count() < pool.pooling_thresholds.max_dynamic_atoms);

    pool.releaseForRequest(rt1);
    try testing.expectEqual(@as(u64, 0), pool.getMetrics().recycles);
}

test "loadHandlerCached embedded path fails cleanly on corrupted bytecode instead of crashing" {
    const allocator = std.heap.c_allocator;

    // Build a minimal but valid handler FunctionBytecode with one int constant
    // holding a rare marker value, so its ConstantTag byte can be located in
    // the serialized blob and flipped to an out-of-range value.
    var source_atoms = zq.AtomTable.init(allocator);
    defer source_atoms.deinit();

    const marker: i32 = 0x11223344;
    var constants = [_]zq.JSValue{zq.JSValue.fromInt(marker)};
    var code_buf = [_]u8{@backingInt(zq.Opcode.ret)};

    const func = try allocator.create(zq.FunctionBytecode);
    defer allocator.destroy(func);
    func.* = .{
        .header = .{},
        .name_atom = 0,
        .arg_count = 0,
        .local_count = 0,
        .stack_size = 1,
        .flags = .{},
        .upvalue_count = 0,
        .upvalue_info = &.{},
        .code = &code_buf,
        .constants = &constants,
        .source_map = null,
        .line_table = null,
    };

    var buffer: [4096]u8 = undefined;
    var writer = zq.bytecode_cache.SliceWriter{ .buffer = &buffer };
    try zq.bytecode_cache.serializeBytecodeWithAtomsAndShapes(func, &source_atoms, &.{}, &writer, allocator);

    const blob = try allocator.dupe(u8, writer.getWritten());
    defer allocator.free(blob);

    const marker_bytes = std.mem.asBytes(&marker);
    const marker_pos = std.mem.find(u8, blob, marker_bytes) orelse return error.MarkerNotFoundInSerializedBlob;
    try testing.expect(marker_pos > 0);
    blob[marker_pos - 1] = 0xFF; // corrupt the preceding ConstantTag byte (was .int = 0)

    // Pre-fix, deserializing this corrupted payload panics inside the raw
    // @enumFromInt in bytecode_cache.zig, taking down the whole process.
    // Post-fix, constructing the pool (which prewarms through
    // loadHandlerCached's embedded fast path) must fail cleanly instead.
    const result = HandlerPool.initWithEmbedded(
        allocator,
        .{},
        "",
        "<embedded>",
        1,
        0,
        blob,
    );
    try testing.expectError(error.InvalidTag, result);
}

// ---------------------------------------------------------------------------
// HandlerPool behavior tests.
// ---------------------------------------------------------------------------

test "HandlerPool basic operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 2, 0);
    defer {
        pool.deinit();
    }

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();

    try std.testing.expectEqualStrings("ok", response.body);
}
// An owned response outlives the slot that produced it: the caller deinits it
// after `executeHandler` has already released the runtime, and a release may
// destroy the slot (recycle policy, arena audit, timeout). Freeing response
// bytes into a destroyed runtime arena is a use-after-free.
test "owned response outlives a recycled runtime slot" {
    const allocator = std.testing.allocator;
    // Body comes from the request, so this misses the static-pattern fast path
    // and takes the extraction path that allocates owned headers and body.
    const handler_code = "function handler(req: Request): Response { return Response.text(req.url); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 1, 0);
    defer pool.deinit();
    // Every release drops the slot, which destroys its lifetime arena.
    pool.setPoolingPolicy(.ephemeral);

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/echo"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();

    try std.testing.expectEqualStrings("/echo", response.body);
    try std.testing.expect(response.headers.items.len > 0);
    // The slot is already gone, so a response homed on its lifetime arena would
    // free into destroyed memory. Reading the bytes back cannot prove that (the
    // read is undefined behavior, not a reliable crash), so assert the home
    // directly: the response must free through the pool's allocator.
    try std.testing.expectEqual(allocator.ptr, response.allocator.ptr);
    try std.testing.expectEqual(allocator.vtable, response.allocator.vtable);
}

// Uses testing.allocator directly so leaks fail rather than being absorbed
// by an arena.
test "HandlerPool teardown leaves no leaks under testing.allocator" {
    const allocator = std.testing.allocator;
    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 2, 0);
    defer pool.deinit();

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();

    try std.testing.expectEqualStrings("ok", response.body);
}
test "HandlerPool cached pattern dispatch transfers ownership without leaks" {
    const allocator = std.testing.allocator;
    const handler_code =
        \\function handler(request: Request): Response {
        \\  const url = request.url;
        \\  if (url === "/api/a") { return Response.text("alpha"); }
        \\  return Response.text("fallback");
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 2, 0);
    defer pool.deinit();

    // Keep the source-compiled runtime checked out so the request must create
    // a second runtime and hydrate it from the shared bytecode cache.
    const warmed_runtime = try pool.pool.acquire();
    defer pool.pool.release(warmed_runtime);

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/api/a"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();

    try std.testing.expectEqualStrings("alpha", response.body);
    try std.testing.expect(pool.cache.hits.load(.monotonic) > 0);
    try std.testing.expect(!pool.cache_disabled.load(.monotonic));
}
test "HandlerPool bytecode cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const handler_code = "function handler(req: Request): Response { return Response.text('cached'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 4, 0);
    defer {
        pool.deinit();
    }

    // First request triggers cache population during prewarm
    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();
    try std.testing.expectEqualStrings("cached", response.body);

    // Cache should have entries (hits from prewarm, misses from first parse)
    const hits = pool.cache.hits.load(.monotonic);
    const misses = pool.cache.misses.load(.monotonic);
    try std.testing.expect(hits + misses >= 1);
    try std.testing.expect(pool.cache.contains(zq.sourceCacheKey(handler_code, "<handler>")));
}
test "HandlerPool handler remains callable across resets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 2, 0);
    defer pool.deinit();

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    const iterations: usize = 200;
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        var response = try pool.executeHandler(request.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("ok", response.body);
    }
}

pub const LifetimeGuardCase = struct {
    name: []const u8,
    handler: []const u8,
    arena_size: usize,
    method: []const u8,
    url: []const u8,
    expected_body: []const u8,
    /// Source name the pool compiles under. A relative import resolves from it.
    filename: []const u8 = "<handler>",
    /// Request body, when the handler reads one.
    body: ?[]const u8 = null,
    /// Status that every response must carry.
    expected_status: u16 = 200,
    /// True when `expected_body` need only occur in the response body.
    body_contains: bool = false,
    /// False when the case overflows its arena by design.
    fits_arena: bool = true,
    /// Request headers as name and value pairs.
    headers: []const [2][]const u8 = &.{},
    /// Error codes of the check when it refuses the handler. A row with codes loads bytecode
    /// that was compiled without the checker.
    unchecked_codes: []const []const u8 = &.{},
};

pub fn guardRequest(allocator: std.mem.Allocator, case: LifetimeGuardCase) !HttpRequestOwned {
    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, case.method),
        .url = try allocator.dupe(u8, case.url),
        .headers = .empty,
        .body = null,
    };
    errdefer request.deinit(allocator);
    request.path = request.url[0 .. std.mem.findScalar(u8, request.url, '?') orelse request.url.len];
    if (case.body) |body| request.body = try allocator.dupe(u8, body);
    for (case.headers) |pair| {
        const key = try allocator.dupe(u8, pair[0]);
        errdefer allocator.free(key);
        const val = try allocator.dupe(u8, pair[1]);
        errdefer allocator.free(val);
        try request.headers.append(allocator, .{ .key = key, .value = val });
    }
    return request;
}

const lifetime_guard_cases = [_]LifetimeGuardCase{
    .{
        .name = "2000 objects overflow a 4 KiB request arena",
        .handler =
        \\function handler(req: Request): Response {
        \\  const arr = [];
        \\  for (const i of range(2000)) {
        \\    arr.push({ i: i });
        \\  }
        \\  return Response.text('done');
        \\}
        ,
        .arena_size = 4096,
        .method = "GET",
        .url = "/",
        .expected_body = "done",
        .fits_arena = false,
    },
    .{
        .name = "2000 objects fit a 4 MiB request arena",
        .handler =
        \\function handler(req: Request): Response {
        \\  const arr = [];
        \\  for (const i of range(2000)) {
        \\    arr.push({ i: i });
        \\  }
        \\  return Response.text('done');
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "done",
    },
    .{
        .name = "join then toUpperCase in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const k = ["k", String(i)].join("");
        \\    const u = k.toUpperCase();
        \\    n = n + u.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "8890",
    },
    .{
        // Each join result is longer than the 512-byte stack buffer, so join
        // builds it in a temporary buffer. The 100 results fit the 192 KiB
        // arena; 100 dead temporary buffers on top of them do not.
        .name = "join longer than 512 bytes in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let big = "xxxxxxxx";
        \\  for (const i of range(7)) {
        \\    big = [big, big].join("");
        \\  }
        \\  let n = 0;
        \\  for (const i of range(100)) {
        \\    const joined = [big, "y"].join("");
        \\    n = n + joined.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 192 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "102500",
    },
    .{
        .name = "String.prototype.concat in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const s = "ab".concat("cd", String(i));
        \\    n = n + s.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "14890",
    },
    .{
        .name = "split in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const parts = "a,b,c,d".split(",");
        \\    n = n + parts.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "8000",
    },
    .{
        .name = "stringifyJson and parseJson in a loop",
        .handler =
        \\import { parseJson, stringifyJson } from "zttp:json";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const encoded = stringifyJson({ a: i, b: "x" });
        \\    if (encoded.ok) {
        \\      const text = String(encoded.value);
        \\      const back = parseJson(text);
        \\      if (back.ok) {
        \\        n = n + text.length;
        \\      }
        \\    }
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "34890",
    },
    .{
        .name = "parseJson of an escaped string in a loop",
        .handler =
        \\import { parseJson } from "zttp:json";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const back = parseJson("{\"a\":\"x\\ny\"}");
        \\    n = n + 1;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "2000",
    },
    .{
        .name = "parseJson of invalid text in a loop",
        .handler =
        \\import { parseJson } from "zttp:json";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const r = parseJson("nope");
        \\    if (r.ok) {
        \\      n = n + 1000;
        \\    }
        \\    n = n + 1;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "2000",
    },
    .{
        .name = "Object.keys in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  const o = { a: 1, b: 2, c: 3 };
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const ks = Object.keys(o);
        \\    n = n + ks.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "6000",
    },
    .{
        .name = "map with an arrow callback in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(2000)) {
        \\    const r = [1, 2, 3].map((x) => x + 1);
        \\    n = n + r.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "6000",
    },
    .{
        .name = "map with a callback that captures a request value in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  const base = req.url;
        \\  let n = 0;
        \\  let last = "";
        \\  for (const i of range(2000)) {
        \\    const r = [1, 2].map((x) => [base, String(x)].join(""));
        \\    n = n + r.length;
        \\    last = r[1] ?? "";
        \\  }
        \\  return Response.text([last, String(n)].join(""));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "/24000",
    },
    .{
        .name = "callback returns a request string to a request variable in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  const base = req.url;
        \\  let last = "";
        \\  for (const i of range(2000)) {
        \\    last = [1, 2].reduce((acc, x) => [base, String(x)].join(""), "");
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "/2",
    },
    .{
        .name = "Request constructor parses a query string in a loop",
        .unchecked_codes = &.{"ZTS214"},
        .handler =
        \\function handler(req: Request): Response {
        \\  let last = "";
        \\  for (const i of range(200)) {
        \\    const r = Request("/x?a=1&b=two&c=three%20four");
        \\    last = [typeof r.query.a, String(r.query.a)].join(":");
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "string:1",
    },
    .{
        .name = "request header lookup by an unknown name in a loop",
        .handler =
        \\function handler(req: Request): Response {
        \\  let last = "";
        \\  for (const i of range(200)) {
        \\    last = String(req.headers.get("X-Trace-Id"));
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "abc123",
        .headers = &.{ .{ "x-other", "1" }, .{ "x-trace-id", "abc123" } },
    },
    .{
        .name = "Response with a custom header object in a loop",
        .unchecked_codes = &.{"ZTS214"},
        .handler =
        \\function handler(req: Request): Response {
        \\  let last = Response.text("none");
        \\  for (const i of range(200)) {
        \\    last = Response("ok", { status: 200, headers: { "x-a": "b", "x-c": "d" } });
        \\  }
        \\  return last;
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "ok",
    },
    .{
        .name = "Request headers append combines two values in a loop",
        .unchecked_codes = &.{"ZTS214"},
        .handler =
        \\function handler(req: Request): Response {
        \\  let last = "";
        \\  for (const i of range(200)) {
        \\    const h = Request("/", { headers: { "x-a": "1" } }).headers;
        \\    h.append("X-A", "2");
        \\    last = String(h.get("x-a"));
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "1, 2",
    },
    .{
        .name = "Request headers delete in a loop",
        .unchecked_codes = &.{"ZTS214"},
        .handler =
        \\function handler(req: Request): Response {
        \\  let last = "";
        \\  for (const i of range(200)) {
        \\    const h = Request("/", { headers: { "x-a": "1", "x-b": "2" } }).headers;
        \\    h.delete("X-A");
        \\    last = String(h.has("x-a"));
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "false",
    },
    .{
        .name = "zttp:json parseJson and stringifyJson in a loop",
        .handler =
        \\import { parseJson, stringifyJson } from "zttp:json";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(200)) {
        \\    const parsed = parseJson('{"a":"b\\u0041","c":[1,2,3]}');
        \\    const text = stringifyJson({ k: "v", i: i });
        \\    n = n + 1;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "200",
    },
    .{
        .name = "zttp:bytes encodeBase64 and bytesFromOctets in a loop",
        .handler =
        \\import { bytesFromOctets, encodeBase64, encodeUtf8 } from "zttp:bytes";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(200)) {
        \\    const b = encodeUtf8("hello");
        \\    const o = bytesFromOctets([1, 2, 3]);
        \\    n = n + encodeBase64(b).length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "1600",
    },
    .{
        .name = "zttp:text slugify in a loop",
        .handler =
        \\import { slugify } from "zttp:text";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(2000)) {
        \\    out = slugify("Hello, Wide World of Zig");
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "hello-wide-world-of-zig",
    },
    .{
        .name = "zttp:text escapeHtml, unescapeHtml, truncate, and mask in a loop",
        .handler =
        \\import { escapeHtml, mask, truncate, unescapeHtml } from "zttp:text";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(200)) {
        \\    const e = escapeHtml("<a & b>");
        \\    const u = unescapeHtml(e);
        \\    const t = truncate("abcdefghij", 5, "...");
        \\    const m = mask("1234567890", 2);
        \\    out = [e, u, t, m].join("|");
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "&lt;a &amp; b&gt;|<a & b>|ab...|********90",
    },
    .{
        .name = "zttp:cache cacheSet of a joined value in a loop",
        .handler =
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(200)) {
        \\    const v = ["value-", String(i), "-", "padding-padding-padding"].join("");
        \\    if (cacheSet("ns", "k", v)) {
        \\      n = n + 1;
        \\    }
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "200",
    },
    .{
        .name = "zttp:cache cacheSet of many keys, cacheGet, and cacheDelete in a loop",
        .handler =
        \\import { cacheDelete, cacheGet, cacheIncr, cacheSet } from "zttp:cache";
        \\function handler(req: Request): Response {
        \\  let last = "";
        \\  for (const i of range(100)) {
        \\    const key = ["key-", String(i)].join("");
        \\    cacheSet("ns", key, "v");
        \\    last = String(cacheGet("ns", key));
        \\    cacheIncr("ns", "counter", 1);
        \\    cacheDelete("ns", key);
        \\  }
        \\  return Response.text(last);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "v",
    },
    .{
        .name = "zttp:crypto base64Encode and base64Decode in a loop",
        .handler =
        \\import { base64Decode, base64Encode } from "zttp:crypto";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(200)) {
        \\    out = base64Decode(base64Encode("hello world"));
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "hello world",
    },
    .{
        .name = "zttp:auth jwtSign and jwtVerify in a loop",
        .handler =
        \\import { jwtSign, jwtVerify } from "zttp:auth";
        \\function handler(req: Request): Response {
        \\  let ok = "";
        \\  for (const i of range(100)) {
        \\    const token = jwtSign('{"sub":"u"}', "secret");
        \\    const r = jwtVerify(token, "secret");
        \\    ok = String(r.ok);
        \\  }
        \\  return Response.text(ok);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "true",
    },
    .{
        .name = "zttp:url urlParse, urlSearchParams, urlEncode, and urlDecode in a loop",
        .handler =
        \\import { urlDecode, urlEncode, urlParse, urlSearchParams } from "zttp:url";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(200)) {
        \\    const p = urlParse("https://example.com/a?x=1&y=two#f");
        \\    const q = urlSearchParams("x=1&y=two");
        \\    out = [urlEncode("a b&c"), urlDecode("a%20b"), String(p.host), String(q.y)].join("|");
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "a%20b%26c|a b|example.com|two",
    },
    .{
        .name = "zttp:http setCookie in a loop",
        .handler =
        \\import { setCookie } from "zttp:http";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(200)) {
        \\    out = setCookie("sid", "abc", { path: "/", maxAge: 60 });
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "sid=abc; Path=/; Max-Age=60",
    },
    .{
        .name = "zttp:sse sseEvents in a loop",
        .handler =
        \\import { sseEvents } from "zttp:sse";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(200)) {
        \\    const r = sseEvents("data: one\n\ndata: two\n\n", { maxBodyBytes: 1024, maxBlockBytes: 256, maxEvents: 8 });
        \\    n = r.value.length;
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "2",
    },
    .{
        .name = "zttp:validate schemaCompile, validateJson, and decodeForm in a loop",
        .handler =
        \\import { decodeForm } from "zttp:decode";
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\function handler(req: Request): Response {
        \\  let out = "";
        \\  for (const i of range(100)) {
        \\    schemaCompile("p", '{"type":"object","required":["a"],"properties":{"a":{"type":"string"}}}');
        \\    const r = validateJson("p", '{"a":"x"}');
        \\    const bad = validateJson("p", '{"a":1}');
        \\    const f = decodeForm("p", "a=hello+world");
        \\    out = [String(r.ok), String(bad.ok), String(f.ok)].join(",");
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "true,false,true",
    },
    .{
        .name = "zttp:ratelimit rateReset then rateCheck in a loop",
        .handler =
        \\import { rateCheck, rateReset } from "zttp:ratelimit";
        \\function handler(req: Request): Response {
        \\  let n = 0;
        \\  for (const i of range(100)) {
        \\    rateReset("client-key");
        \\    const r = rateCheck("client-key", 5, 60);
        \\    if (r.ok) {
        \\      n = n + 1;
        \\    }
        \\  }
        \\  return Response.text(String(n));
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "100",
    },
    .{
        .name = "returned Response with a custom header object",
        .unchecked_codes = &.{"ZTS214"},
        .handler =
        \\function handler(req: Request): Response {
        \\  return Response("ok", { status: 200, headers: { "x-a": "b", "x-c": "d" } });
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "ok",
    },
    .{
        .name = "object spread of a literal into a new object",
        .handler =
        \\function handler(req: Request): Response {
        \\  const base = { a: 1, b: 2 };
        \\  const merged = { ...base, c: 3 };
        \\  return Response.json({ merged: merged });
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "{\"merged\":{\"a\":1,\"b\":2,\"c\":3}}",
    },
};

/// Count of lifetime-arena allocations on the pool's only runtime. A runtime
/// that serves requests must keep this count fixed once it has warmed up.
fn lifetimeAllocs(pool: *HandlerPool) !u64 {
    var lease = try pool.acquireWorkerRuntime();
    defer lease.deinit();
    return lease.base_rt.getStats().lifetime_allocs;
}

fn runLifetimeGuardCase(case: LifetimeGuardCase) !void {
    return runLifetimeGuardCaseWith(case, .{ .arena_size = case.arena_size });
}

/// Unchecked bytecode for a row that the check refuses, null for a row that it accepts.
fn guardBytecode(allocator: std.mem.Allocator, handler: []const u8, codes: []const []const u8) !?[]u8 {
    if (codes.len == 0) return null;
    return try unchecked.uncheckedBytecodeForTest(allocator, handler, codes);
}

/// Fail unless `response` carries the status and body that `case` expects.
fn expectGuardResponse(case: LifetimeGuardCase, response: *const HttpResponse) !void {
    try std.testing.expectEqual(case.expected_status, response.status);
    if (case.body_contains) {
        try std.testing.expect(std.mem.find(u8, response.body, case.expected_body) != null);
    } else {
        try std.testing.expectEqualStrings(case.expected_body, response.body);
    }
}

pub fn runLifetimeGuardCaseWith(case: LifetimeGuardCase, config: runtime_config_mod.RuntimeConfig) !void {
    const allocator = std.testing.allocator;
    const bytes = try guardBytecode(allocator, case.handler, case.unchecked_codes);
    defer if (bytes) |b| allocator.free(b);
    var pool = try HandlerPool.initWithEmbedded(allocator, config, case.handler, case.filename, 1, 0, bytes);
    defer pool.deinit();

    var request = try guardRequest(allocator, case);
    defer request.deinit(allocator);

    var warmup: usize = 0;
    while (warmup < 4) : (warmup += 1) {
        var handle = try pool.executeHandlerBorrowed(request.asView());
        defer handle.deinit();
        try expectGuardResponse(case, &handle.response);
    }
    const after_warmup = try lifetimeAllocs(&pool);

    var measured: usize = 0;
    while (measured < 8) : (measured += 1) {
        var handle = try pool.executeHandlerBorrowed(request.asView());
        defer handle.deinit();
        try expectGuardResponse(case, &handle.response);
    }
    const after_measured = try lifetimeAllocs(&pool);

    std.testing.expectEqual(after_warmup, after_measured) catch |err| {
        std.debug.print(
            "lifetime guard case \"{s}\": lifetime_allocs {d} -> {d} (delta {d})\n",
            .{ case.name, after_warmup, after_measured, after_measured - after_warmup },
        );
        return err;
    };
}

/// A loopback HTTP server that answers a fixed number of GET requests with a
/// fixed response, so the guard can drive `fetchSync` from a handler.
const FetchUpstream = struct {
    allocator: std.mem.Allocator,
    io_backend: std.Io.Threaded,
    listener: std.Io.net.Server,
    port: u16,
    connections: usize,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    fn create(allocator: std.mem.Allocator, connections: usize) !*FetchUpstream {
        const self = try allocator.create(FetchUpstream);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io_backend = std.Io.Threaded.init(allocator, .{ .environ = .empty }),
            .listener = undefined,
            .port = 0,
            .connections = connections,
        };
        errdefer self.io_backend.deinit();
        const io = self.io_backend.io();
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.listener = try address.listen(io, .{ .reuse_address = true });
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn destroy(self: *FetchUpstream) void {
        self.stopping.store(true, .release);
        const io = self.io_backend.io();
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |address| {
            if (address.connect(io, .{ .mode = .stream })) |wake| {
                var stream = wake;
                stream.close(io);
            } else |_| {}
        } else |_| {}
        if (self.thread) |thread| thread.join();
        self.listener.deinit(io);
        self.io_backend.deinit();
        self.allocator.destroy(self);
    }

    fn serve(self: *FetchUpstream) void {
        const io = self.io_backend.io();
        var served: usize = 0;
        while (served < self.connections and !self.stopping.load(.acquire)) : (served += 1) {
            var stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            if (self.stopping.load(.acquire)) return;
            var seen: std.ArrayList(u8) = .empty;
            defer seen.deinit(self.allocator);
            while (std.mem.find(u8, seen.items, "\r\n\r\n") == null) {
                var chunk: [1024]u8 = undefined;
                var vecs: [1][]u8 = .{chunk[0..]};
                const result = stream.readWithControl(io, &vecs, &.{}) catch return;
                if (result.data_len == 0) return;
                seen.appendSlice(self.allocator, chunk[0..result.data_len]) catch return;
            }
            var out_buf: [512]u8 = undefined;
            var writer = stream.writer(io, &out_buf);
            writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Up: yes\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello") catch return;
            writer.interface.flush() catch return;
        }
    }
};

test "HandlerPool outbound fetch does not reach the lifetime arena" {
    const upstream = try FetchUpstream.create(std.testing.allocator, 12);
    defer upstream.destroy();

    const handler = try std.fmt.allocPrint(std.testing.allocator,
        \\import {{ fetch }} from "zttp:fetch";
        \\function handler(req: Request): Response {{
        \\  const r = fetch("http://127.0.0.1:{d}/data", {{ method: "GET" }});
        \\  return Response.text([String(r.status), r.text(), String(r.headers.get("x-up"))].join(""));
        \\}}
    , .{upstream.port});
    defer std.testing.allocator.free(handler);

    try runLifetimeGuardCaseWith(.{
        .name = "fetch to a loopback server",
        .handler = handler,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "200helloyes",
    }, .{
        .arena_size = 4 * 1024 * 1024,
        .outbound_http_enabled = true,
        .outbound_allow_host = "127.0.0.1",
        .outbound_timeout_ms = 5_000,
        .dev_capability_policy = .{ .egress_scopes = (zq.endpoint.ScopeSet{}).with(.loopback) },
    });
}

// unchecked-bytecode guard: the checker refuses header-object inits (ZTS214, ZTS106); request memory still must not reach the lifetime arena.
test "HandlerPool request memory does not reach the lifetime arena" {
    for (lifetime_guard_cases) |case| {
        try runLifetimeGuardCase(case);
    }
}

fn expectResponseBufferRelease(method: []const u8, small_body: []const u8, large_len: usize) !void {
    var backing: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{};
    defer std.testing.expectEqual(.ok, backing.deinit()) catch unreachable;

    const source =
        \\function handler(req: Request): Proof<Response, "state_isolated"> {
        \\  const text = "x".repeat(req.path === "/large" ? 1048576 : 1) ?? "";
        \\  if (req.method === "GET") {
        \\    return Response.json([text, text, text, text, text, text, text, text]);
        \\  }
        \\  return Response.html(renderToString(h("p", {}, text, text, text, text, text, text, text, text)));
        \\}
    ;
    var pool = try HandlerPool.init(backing.allocator(), .{ .arena_size = 4 * 1024 * 1024 }, source, "writer-retention.ts", 1, 0);
    defer pool.deinit();

    const small: HttpRequestView = .{ .method = method, .url = "/", .path = "/", .headers = .empty, .body = null };
    {
        var response = try pool.executeHandlerBorrowed(small);
        defer response.deinit();
        try std.testing.expectEqual(@as(u16, 200), response.response.status);
        try std.testing.expectEqualStrings(small_body, response.response.body);
    }
    const warmed_bytes = backing.total_requested_bytes;
    {
        var response = try pool.executeHandlerBorrowed(.{ .method = method, .url = "/large", .path = "/large", .headers = .empty, .body = null });
        defer response.deinit();
        try std.testing.expectEqual(@as(u16, 200), response.response.status);
        try std.testing.expectEqual(large_len, response.response.body.len);
    }
    {
        var response = try pool.executeHandlerBorrowed(small);
        defer response.deinit();
        try std.testing.expectEqual(@as(u16, 200), response.response.status);
        try std.testing.expectEqualStrings(small_body, response.response.body);
    }
    try std.testing.expectEqual(warmed_bytes, backing.total_requested_bytes);
}

test "large response buffers do not stay allocated in a reused runtime" {
    try expectResponseBufferRelease("GET", "[\"x\",\"x\",\"x\",\"x\",\"x\",\"x\",\"x\",\"x\"]", 8388633);
    try expectResponseBufferRelease("POST", "<p>xxxxxxxx</p>", 8388615);
}

fn runTwiceOnOneRuntime(case: LifetimeGuardCase) !void {
    const allocator = std.testing.allocator;
    const bytes = try guardBytecode(allocator, case.handler, case.unchecked_codes);
    defer if (bytes) |b| allocator.free(b);
    var pool = try HandlerPool.initWithEmbedded(allocator, .{ .arena_size = case.arena_size }, case.handler, "<handler>", 1, 0, bytes);
    defer pool.deinit();

    var request = try guardRequest(allocator, case);
    defer request.deinit(allocator);

    var run: usize = 0;
    while (run < 2) : (run += 1) {
        var handle = try pool.executeHandlerBorrowed(request.asView());
        defer handle.deinit();
        try std.testing.expectEqualStrings(case.expected_body, handle.response.body);
    }

    var lease = try pool.acquireWorkerRuntime();
    defer lease.deinit();
    try std.testing.expectEqual(@as(u64, 0), lease.base_rt.getStats().overflow_count);
}

// unchecked-bytecode guard: the checker refuses header-object inits (ZTS214, ZTS106); repeated requests still must not overflow the arena.
test "HandlerPool request results repeat on one runtime without arena overflow" {
    for (lifetime_guard_cases) |case| {
        if (!case.fits_arena) continue;
        runTwiceOnOneRuntime(case) catch |err| {
            std.debug.print("repeat-run case \"{s}\": {s}\n", .{ case.name, @errorName(err) });
            return err;
        };
    }
}

const CrossResetCase = struct {
    name: []const u8,
    handler: []const u8,
    first_body: []const u8,
    second_body: []const u8,
};

/// A request reads what the previous request wrote into module state, then
/// writes a new value. The reset between the two requests frees the request
/// arena, so a store that kept request memory would return garbage.
const cross_reset_cases = [_]CrossResetCase{
    .{
        .name = "cacheGet then cacheSet",
        .handler =
        \\import { cacheGet, cacheSet } from "zttp:cache";
        \\function handler(req: Request): Response {
        \\  const prev = cacheGet("ns", "k");
        \\  cacheSet("ns", "k", ["fresh", "-", "value"].join(""));
        \\  return Response.text(String(prev));
        \\}
        ,
        .first_body = "undefined",
        .second_body = "fresh-value",
    },
    .{
        .name = "validateJson then schemaCompile",
        .handler =
        \\import { schemaCompile, validateJson } from "zttp:validate";
        \\function handler(req: Request): Response {
        \\  const prev = validateJson("p", '{"a":"x"}');
        \\  schemaCompile("p", '{"type":"object","required":["a"],"properties":{"a":{"type":"string"}}}');
        \\  return Response.text(String(prev.ok));
        \\}
        ,
        .first_body = "false",
        .second_body = "true",
    },
    .{
        .name = "rateCheck remaining counts down across a reset",
        .handler =
        \\import { rateCheck } from "zttp:ratelimit";
        \\function handler(req: Request): Response {
        \\  const r = rateCheck("client-key", 5, 60);
        \\  return Response.text(String(r.value.remaining));
        \\}
        ,
        .first_body = "4",
        .second_body = "3",
    },
};

test "HandlerPool module state written by one request is read by the next after a reset" {
    const allocator = std.testing.allocator;
    for (cross_reset_cases) |case| {
        var pool = try HandlerPool.init(allocator, .{ .arena_size = 4 * 1024 * 1024 }, case.handler, "<handler>", 1, 0);
        defer pool.deinit();

        var request = try guardRequest(allocator, .{
            .name = case.name,
            .handler = case.handler,
            .arena_size = 4 * 1024 * 1024,
            .method = "GET",
            .url = "/",
            .expected_body = case.second_body,
        });
        defer request.deinit(allocator);

        {
            var handle = try pool.executeHandlerBorrowed(request.asView());
            defer handle.deinit();
            std.testing.expectEqualStrings(case.first_body, handle.response.body) catch |err| {
                std.debug.print("cross-reset case \"{s}\": first run\n", .{case.name});
                return err;
            };
        }
        {
            var handle = try pool.executeHandlerBorrowed(request.asView());
            defer handle.deinit();
            std.testing.expectEqualStrings(case.second_body, handle.response.body) catch |err| {
                std.debug.print("cross-reset case \"{s}\": second run\n", .{case.name});
                return err;
            };
        }

        var lease = try pool.acquireWorkerRuntime();
        defer lease.deinit();
        try std.testing.expectEqual(@as(u64, 0), lease.base_rt.getStats().overflow_count);
    }
}

test "HandlerPool frees module state at teardown after cacheSet" {
    // std.testing.allocator reports a store that the pool leaves behind.
    const allocator = std.testing.allocator;
    const handler =
        \\import { cacheSet } from "zttp:cache";
        \\function handler(req: Request): Response {
        \\  cacheSet("ns", "k", ["a", "b"].join(""));
        \\  cacheSet("ns", "k", ["c", "d"].join(""));
        \\  return Response.text("done");
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{ .arena_size = 4 * 1024 * 1024 }, handler, "<handler>", 1, 0);
    defer pool.deinit();

    var request = try guardRequest(allocator, .{
        .name = "teardown after cacheSet",
        .handler = handler,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "done",
    });
    defer request.deinit(allocator);

    var handle = try pool.executeHandlerBorrowed(request.asView());
    defer handle.deinit();
    try std.testing.expectEqualStrings("done", handle.response.body);
}

test "HandlerPool sql queries with parameters do not reach the lifetime arena" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/guard.db", .{tmp.sub_path});
    defer allocator.free(db_path);

    try runLifetimeGuardCaseWith(.{
        .name = "sqlOne with parameters in a loop",
        .handler =
        \\import { sql, sqlOne } from "zttp:sql";
        \\function handler(req: Request): Response {
        \\  sql("pick", "SELECT :n AS n");
        \\  let out = "";
        \\  for (const i of range(50)) {
        \\    const r = sqlOne("pick", { n: 7 });
        \\    out = String(r.n);
        \\  }
        \\  return Response.text(out);
        \\}
        ,
        .arena_size = 4 * 1024 * 1024,
        .method = "GET",
        .url = "/",
        .expected_body = "7",
    }, .{
        .arena_size = 4 * 1024 * 1024,
        .sqlite_path = db_path,
        .dev_capability_policy = .{
            .sql = .{
                .enabled = true,
                .queries = &.{zq.handler_policy.normalizedSqlQuery("pick", true)},
            },
        },
    });
}

const EscapeCase = struct {
    name: []const u8,
    handler: []const u8,
    unchecked_codes: []const []const u8 = &.{},
};

/// A request that stores a request-scoped string in module state must fail the
/// same way whichever builtin made the string.
const escape_cases = [_]EscapeCase{
    .{
        .name = "join result assigned to a module-level let",
        .handler =
        \\let x = "";
        \\function handler(req: Request): Response {
        \\  x = ["a", "b"].join("");
        \\  return Response.text(x);
        \\}
        ,
    },
    .{
        .name = "toUpperCase result assigned to a module-level let",
        .handler =
        \\let x = "";
        \\function handler(req: Request): Response {
        \\  const s = "ab";
        \\  x = s.toUpperCase();
        \\  return Response.text(x);
        \\}
        ,
    },
    .{
        .name = "concat result assigned to a module-level let",
        .handler =
        \\let x = "";
        \\function handler(req: Request): Response {
        \\  const s = "ab";
        \\  x = s.concat("cd");
        \\  return Response.text(x);
        \\}
        ,
    },
    .{
        .name = "toUpperCase result stored in a module-level object",
        .handler =
        \\const store = { v: "" };
        \\function handler(req: Request): Response {
        \\  const s = "ab";
        \\  store.v = s.toUpperCase();
        \\  return Response.text(store.v);
        \\}
        ,
    },
    .{
        .name = "join result pushed onto a module-level array",
        .unchecked_codes = &.{"ZTS203"},
        .handler =
        \\const store = [];
        \\function handler(req: Request): Response {
        \\  store.push(["a", "b"].join(""));
        \\  return Response.text(store[0]);
        \\}
        ,
    },
    .{
        .name = "toUpperCase result pushed onto a module-level array",
        .unchecked_codes = &.{"ZTS203"},
        .handler =
        \\const store = [];
        \\function handler(req: Request): Response {
        \\  const s = "ab";
        \\  store.push(s.toUpperCase());
        \\  return Response.text(store[0]);
        \\}
        ,
    },
};

// unchecked-bytecode guard: the checker refuses an array push of a string (ZTS203); the runtime guard still refuses the escape.
test "HandlerPool refuses a request-scoped builtin result stored in module state" {
    const allocator = std.testing.allocator;
    for (escape_cases) |case| {
        const bytes = try guardBytecode(allocator, case.handler, case.unchecked_codes);
        defer if (bytes) |b| allocator.free(b);
        var pool = try HandlerPool.initWithEmbedded(allocator, .{}, case.handler, "<handler>", 1, 0, bytes);
        defer pool.deinit();
        var request = HttpRequestOwned{
            .method = try allocator.dupe(u8, "GET"),
            .url = try allocator.dupe(u8, "/"),
            .headers = .empty,
            .body = null,
        };
        defer request.deinit(allocator);
        std.testing.expectError(error.HandlerError, pool.executeHandlerBorrowed(request.asView())) catch |err| {
            std.debug.print("escape case \"{s}\": expected HandlerError\n", .{case.name});
            return err;
        };
    }
}

test "HandlerPool exhaustion and recovery" {
    const allocator = std.heap.c_allocator;

    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 2, 0);
    defer pool.deinit();
    pool.acquire_timeout_ms = 0;

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var lease1 = try pool.acquireWorkerRuntime();
    var lease1_active = true;
    defer if (lease1_active) lease1.deinit();
    var lease2 = try pool.acquireWorkerRuntime();
    defer lease2.deinit();

    try std.testing.expectError(error.PoolExhausted, pool.acquireWorkerRuntime());
    const metrics = pool.getMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.exhausted);

    lease1.deinit();
    lease1_active = false;

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();
    try std.testing.expectEqualStrings("ok", response.body);
}
test "HandlerPool owned response survives pooled reuse" {
    const allocator = std.heap.c_allocator;

    const handler_code =
        \\function handler(req: Request): Response {
        \\  return Response.text(req.body ?? "");
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 1, 0);
    defer pool.deinit();

    var first_request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "POST"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = try allocator.dupe(u8, "first"),
    };
    defer first_request.deinit(allocator);

    var second_request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "POST"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = try allocator.dupe(u8, "second"),
    };
    defer second_request.deinit(allocator);

    var first_response = try pool.executeHandler(first_request.asView());
    defer first_response.deinit();

    var second_response = try pool.executeHandler(second_request.asView());
    defer second_response.deinit();

    try std.testing.expectEqualStrings("first", first_response.body);
    try std.testing.expectEqualStrings("second", second_response.body);
}
test "HandlerPool borrowed response pins runtime until release" {
    const allocator = std.heap.c_allocator;

    const handler_code =
        \\function handler(req: Request): Response {
        \\  return Response.text(req.body ?? "");
        \\}
    ;
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 1, 0);
    defer pool.deinit();
    pool.acquire_timeout_ms = 0;

    var first_request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "POST"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = try allocator.dupe(u8, "first"),
    };
    defer first_request.deinit(allocator);

    var second_request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "POST"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = try allocator.dupe(u8, "second"),
    };
    defer second_request.deinit(allocator);

    var handle = try pool.executeHandlerBorrowed(first_request.asView());
    try std.testing.expectEqualStrings("first", handle.response.body);
    try std.testing.expectError(error.PoolExhausted, pool.executeHandler(second_request.asView()));

    handle.deinit();

    var response = try pool.executeHandler(second_request.asView());
    defer response.deinit();
    try std.testing.expectEqualStrings("second", response.body);
}
test "HandlerPool pooled teardown survives repeated pool lifecycles" {
    const allocator = std.heap.c_allocator;
    const handler_code =
        \\function handler(req: Request): Response {
        \\  return Response.text(req.body ?? "ok");
        \\}
    ;

    const Cycle = struct {
        fn run(test_allocator: std.mem.Allocator, handler_source: []const u8, cycle: usize) !void {
            var pool = try HandlerPool.init(test_allocator, .{}, handler_source, "<handler>", 2, 0);
            defer pool.deinit();
            pool.acquire_timeout_ms = 0;

            var first_request = HttpRequestOwned{
                .method = try test_allocator.dupe(u8, "POST"),
                .url = try test_allocator.dupe(u8, "/"),
                .headers = .empty,
                .body = try test_allocator.print("first-{d}", .{cycle}),
            };
            defer first_request.deinit(test_allocator);

            var second_request = HttpRequestOwned{
                .method = try test_allocator.dupe(u8, "POST"),
                .url = try test_allocator.dupe(u8, "/"),
                .headers = .empty,
                .body = try test_allocator.print("second-{d}", .{cycle}),
            };
            defer second_request.deinit(test_allocator);

            var lease1 = try pool.acquireWorkerRuntime();
            var lease1_active = true;
            defer if (lease1_active) lease1.deinit();
            var lease2 = try pool.acquireWorkerRuntime();
            var lease2_active = true;
            defer if (lease2_active) lease2.deinit();

            const hits = pool.cache.hits.load(.acquire);
            const misses = pool.cache.misses.load(.acquire);
            try std.testing.expect(hits >= 1);
            try std.testing.expect(misses >= 1);

            try std.testing.expectError(error.PoolExhausted, pool.acquireWorkerRuntime());

            lease2.deinit();
            lease2_active = false;

            var first_response = try pool.executeHandler(first_request.asView());
            defer first_response.deinit();

            var second_response = try pool.executeHandler(second_request.asView());
            defer second_response.deinit();

            try std.testing.expectEqualStrings(first_request.body.?, first_response.body);
            try std.testing.expectEqualStrings(second_request.body.?, second_response.body);

            var handle = try pool.executeHandlerBorrowed(first_request.asView());
            try std.testing.expectEqualStrings(first_request.body.?, handle.response.body);
            try std.testing.expectError(error.PoolExhausted, pool.executeHandler(second_request.asView()));

            handle.deinit();
            lease1.deinit();
            lease1_active = false;

            var recovered = try pool.executeHandler(second_request.asView());
            defer recovered.deinit();
            try std.testing.expectEqualStrings(second_request.body.?, recovered.body);

            const metrics = pool.getMetrics();
            try std.testing.expect(metrics.exhausted >= 2);
        }
    };

    var cycle: usize = 0;
    while (cycle < 32) : (cycle += 1) {
        try Cycle.run(allocator, handler_code, cycle);
    }
}
test "HandlerPool does not leak request data across pooled requests" {
    const allocator = std.heap.c_allocator;

    // The handler reflects every request-scoped input back into the response.
    // If body, a header, or the url survived a runtime recycle, a request with
    // none of them set would echo a prior request's values.
    const handler_code =
        \\function handler(req: Request): Response {
        \\  return Response.json({
        \\    body: req.body ?? "NONE",
        \\    secret: req.headers.get("x-secret") ?? "NONE",
        \\    url: req.url,
        \\  });
        \\}
    ;

    // Pool size 1 forces every request onto the same recycled runtime.
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 1, 0);
    defer pool.deinit();

    const Probe = struct {
        fn tainted(a: std.mem.Allocator, marker: []const u8) !HttpRequestOwned {
            var req = HttpRequestOwned{
                .method = try a.dupe(u8, "POST"),
                .url = try a.print("/path-{s}", .{marker}),
                .headers = .empty,
                .body = try a.print("BODY-{s}", .{marker}),
            };
            try req.headers.append(a, .{
                .key = try a.dupe(u8, "X-Secret"),
                .value = try a.print("SECRET-{s}", .{marker}),
            });
            return req;
        }
        fn clean(a: std.mem.Allocator) !HttpRequestOwned {
            return HttpRequestOwned{
                .method = try a.dupe(u8, "GET"),
                .url = try a.dupe(u8, "/clean"),
                .headers = .empty,
                .body = null,
            };
        }
    };

    // Alternate tainted and clean requests so the recycle is exercised in both
    // directions across several cycles on the one shared runtime.
    var cycle: usize = 0;
    while (cycle < 4) : (cycle += 1) {
        var marker_buf: [16]u8 = undefined;
        const marker = try std.fmt.bufPrint(&marker_buf, "{d}", .{cycle});

        var tainted_req = try Probe.tainted(allocator, marker);
        defer tainted_req.deinit(allocator);
        var tainted_resp = try pool.executeHandler(tainted_req.asView());
        defer tainted_resp.deinit();
        // The tainted request must see exactly its own data.
        try std.testing.expect(std.mem.find(u8, tainted_resp.body, "BODY-") != null);
        try std.testing.expect(std.mem.find(u8, tainted_resp.body, "SECRET-") != null);

        var clean_req = try Probe.clean(allocator);
        defer clean_req.deinit(allocator);
        var clean_resp = try pool.executeHandler(clean_req.asView());
        defer clean_resp.deinit();
        // The clean request, on the same recycled runtime, must carry none of
        // the prior request's body, header, or url.
        try std.testing.expect(std.mem.find(u8, clean_resp.body, "BODY-") == null);
        try std.testing.expect(std.mem.find(u8, clean_resp.body, "SECRET-") == null);
        try std.testing.expect(std.mem.find(u8, clean_resp.body, "path-") == null);
    }
}
test "reloadSourceGeneration swaps handler code and new requests use new handler" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const old_code = "function handler(req: Request): Response { return Response.text('v1'); }";
    var pool = try HandlerPool.init(allocator, .{}, old_code, "<handler>", 2, 0);
    defer pool.deinit();

    // Execute with old handler
    var req = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer req.deinit(allocator);

    {
        var response = try pool.executeHandler(req.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("v1", response.body);
    }

    // Reload with new handler
    const new_code = "function handler(req: Request): Response { return Response.text('v2'); }";
    const invalidated = try pool.reloadSourceGeneration(new_code, "<handler>", null, null, null);
    try std.testing.expect(invalidated > 0);

    // Execute with new handler - should return v2
    {
        var response = try pool.executeHandler(req.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("v2", response.body);
    }
}
test "reloadSourceGeneration clears bytecode cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const old_code = "function handler(req: Request): Response { return Response.text('cached-v1'); }";
    var pool = try HandlerPool.init(allocator, .{}, old_code, "<handler>", 2, 0);
    defer pool.deinit();

    // Execute to populate cache
    var req = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer req.deinit(allocator);

    {
        var response = try pool.executeHandler(req.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("cached-v1", response.body);
    }

    // Cache should have entries
    try std.testing.expect(pool.cache.count() > 0);

    // Reload clears cache
    _ = try pool.reloadSourceGeneration(
        "function handler(req: Request): Response { return Response.text('cached-v2'); }",
        "<handler>",
        null,
        null,
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), pool.cache.count());

    // New request uses new handler
    {
        var response = try pool.executeHandler(req.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("cached-v2", response.body);
    }
}

test "policy swap retains the old generation for an in-flight runtime" {
    const allocator = std.testing.allocator;
    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(
        allocator,
        .{ .dev_capability_policy = .{
            .env = .{ .enabled = true, .values = &.{"OLD_KEY"} },
        } },
        handler_code,
        "<handler>",
        2,
        0,
    );
    defer pool.deinit();

    var old_lease = try pool.acquireWorkerRuntime();
    defer old_lease.deinit();
    const old_generation = old_lease.runtime.policy_generation.?;
    try std.testing.expectEqual(@as(u64, 1), old_generation.id);
    try std.testing.expectEqual(old_generation.id, old_lease.runtime.ctx.policy_generation);

    try pool.installDevPolicyGeneration(.{ .policy = .{
        .env = .{ .enabled = true, .values = &.{"NEW_KEY"} },
    } }, null);

    var new_lease = try pool.acquireWorkerRuntime();
    defer new_lease.deinit();
    const new_generation = new_lease.runtime.policy_generation.?;
    try std.testing.expectEqual(@as(u64, 2), new_generation.id);
    try std.testing.expectEqual(new_generation.id, new_lease.runtime.ctx.policy_generation);
    try std.testing.expect(old_generation != new_generation);
    try std.testing.expect(old_generation.policy.allowsEnv("OLD_KEY"));
    try std.testing.expect(!old_generation.policy.allowsEnv("NEW_KEY"));
    try std.testing.expect(new_generation.policy.allowsEnv("NEW_KEY"));
    try std.testing.expect(!new_generation.policy.allowsEnv("OLD_KEY"));
}

test "fallible policy and handler swaps leave the active generation unchanged" {
    const allocator = std.testing.allocator;
    const old_code = "function handler(req: Request): Response { return Response.text('old'); }";
    var pool = try HandlerPool.init(allocator, .{}, old_code, "<old>", 1, 0);
    defer pool.deinit();

    const old_generation = pool.policy_generation;
    const old_reload = pool.reload_generation.load(.acquire);
    const duplicate = [_][]const u8{ "DUP", "DUP" };
    const invalid = zq.RuntimePolicy{
        .env = .{ .enabled = true, .values = &duplicate },
    };

    try std.testing.expectError(error.DuplicateEntry, pool.installDevPolicyGeneration(.{ .policy = invalid }, null));
    try std.testing.expect(pool.policy_generation == old_generation);
    try std.testing.expectEqual(old_reload, pool.reload_generation.load(.acquire));

    try std.testing.expectError(
        error.DuplicateEntry,
        pool.reloadSourceGeneration("function handler(req: Request): Response { return Response.text('new'); }", "<new>", null, .{ .policy = invalid }, null),
    );
    try std.testing.expectEqualStrings(old_code, pool.handler_code);
    try std.testing.expectEqualStrings("<old>", pool.handler_filename);
    try std.testing.expect(pool.policy_generation == old_generation);
    try std.testing.expectEqual(old_reload, pool.reload_generation.load(.acquire));
}

test "a guarded pool owns one index and refuses an unchecked reload" {
    const allocator = std.testing.allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{
            .dev_capability_policy = .{
                .egress = .{ .enabled = true, .values = &.{"https://guarded.example:443"} },
            },
            .runtime_policy_index_required = true,
        },
        "function handler(req: Request): Response { return Response.text('guarded'); }",
        "<handler>",
        1,
        0,
    );
    defer pool.deinit();

    try std.testing.expect(pool.policy_generation.index != null);
    try std.testing.expect(pool.policy_generation.policy.installed_index != null);
    try std.testing.expectError(
        error.GuardedGenerationSwapRefused,
        pool.reloadSourceGeneration("function handler(req: Request): Response { return Response.text('unchecked'); }", "<new>", null, null, null),
    );
    try std.testing.expectError(
        error.GuardedGenerationSwapRefused,
        pool.reloadSourceGeneration("function handler(req: Request): Response { return Response.text('unchecked'); }", "<new>", null, .{ .policy = .{} }, null),
    );
}
// Probe HandlerPool.init under FailingAllocator at every allocation site.
// The pool init walks LockFreePool slot allocation, one arena per slot,
// handler-source parse/compile during prewarm, bytecode cache state, and
// (when configured) trace mutex creation — a long errdefer chain.
//
// First run of this harness found a real leak: when prewarm's
// installHttpConstructors failed inside addDynamicMethod, the just-created
// prototype objects were not yet registered in ctx.builtin_objects, and native
// function objects created by addMethod had no errdefer owner before property
// installation. The allocator walk keeps those ownership edges transactional.
test "HandlerPool init under FailingAllocator never leaks" {
    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";

    const Probe = struct {
        fn run(handler: []const u8, fail_at: usize) !bool {
            var leak_detector: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
            const child = leak_detector.allocator();
            var failing = std.testing.FailingAllocator.init(child, .{ .fail_index = fail_at });

            const result = HandlerPool.init(failing.allocator(), .{}, handler, "<handler>", 1, 0);
            if (result) |pool| {
                var pool_mut = pool;
                pool_mut.deinit();
                const leak_check = leak_detector.deinit();
                if (leak_check != 0) std.debug.print("HandlerPool.init leaked on success after fail_at={d}\n", .{fail_at});
                try std.testing.expectEqual(@as(usize, 0), leak_check);
                return true;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                const leak_check = leak_detector.deinit();
                if (leak_check != 0) std.debug.print("HandlerPool.init leaked on fail_at={d}\n", .{fail_at});
                try std.testing.expectEqual(@as(usize, 0), leak_check);
                return false;
            }
        }
    };

    const regression_fail_points = [_]usize{
        0,
        1,
        // Prototype/console/native module ownership failures found while
        // unskipping this test for v0.2.0.
        1489,
        1535,
        // Parser scope initialization returns OutOfMemory, and does not panic,
        // on this part of prewarm.
        2048,
    };
    for (regression_fail_points) |fail_at| {
        _ = try Probe.run(handler_code, fail_at);
    }

    {
        var leak_detector: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 0 });
        const child = leak_detector.allocator();
        var probe = std.testing.FailingAllocator.init(child, .{ .fail_index = std.math.maxInt(usize) });

        var pool = try HandlerPool.init(probe.allocator(), .{}, handler_code, "<handler>", 1, 0);
        pool.deinit();
        const leak_check = leak_detector.deinit();
        if (leak_check != 0) std.debug.print("HandlerPool.init leaked on success probe\n", .{});
        try std.testing.expectEqual(@as(usize, 0), leak_check);
    }

    if (std.c.getenv("ZTS_RUN_OOM_SWEEP") != null) {
        var fail_at: usize = 0;
        const max_steps: usize = 8192;
        while (fail_at < max_steps) : (fail_at += 1) {
            if (try Probe.run(handler_code, fail_at)) break;
        } else {
            std.debug.print("HandlerPool.init did not succeed within {d} injected allocation failures\n", .{max_steps});
            return error.TestExpectedSuccess;
        }
    }
}
test "HandlerPool concurrent stress" {
    // Expensive opt-in stress test. Stable on Zig 0.16.0 (5/5 runs).
    // Run explicitly with: ZTS_RUN_STRESS_TESTS=1 zig build test-zruntime
    if (std.c.getenv("ZTS_RUN_STRESS_TESTS") == null) return error.SkipZigTest;

    const allocator = std.heap.c_allocator;

    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 8, 0);
    defer pool.deinit();

    const thread_count: usize = 8;
    const iterations: usize = 200;

    var errors = std.atomic.Value(u32).init(0);

    const ThreadCtx = struct {
        pool: *HandlerPool,
        allocator: std.mem.Allocator,
        errors: *std.atomic.Value(u32),
    };

    const Worker = struct {
        fn run(ctx: *ThreadCtx) void {
            const method = ctx.allocator.dupe(u8, "GET") catch {
                _ = ctx.errors.fetchAdd(1, .acq_rel);
                return;
            };
            const url = ctx.allocator.dupe(u8, "/") catch {
                ctx.allocator.free(method);
                _ = ctx.errors.fetchAdd(1, .acq_rel);
                return;
            };
            var request = HttpRequestOwned{
                .method = method,
                .url = url,
                .headers = .empty,
                .body = null,
            };
            defer request.deinit(ctx.allocator);

            var i: usize = 0;
            while (i < iterations) : (i += 1) {
                var response = ctx.pool.executeHandler(request.asView()) catch {
                    _ = ctx.errors.fetchAdd(1, .acq_rel);
                    continue;
                };
                response.deinit();
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    var contexts: [thread_count]ThreadCtx = undefined;
    for (0..thread_count) |i| {
        contexts[i] = .{
            .pool = &pool,
            .allocator = allocator,
            .errors = &errors,
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&contexts[i]});
    }
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(u32, 0), errors.load(.acquire));
}
test "HandlerPool high contention stress" {
    const allocator = std.heap.c_allocator;

    const handler_code = "function handler(req: Request): Response { return Response.text('ok'); }";
    // Use larger pool (8 slots) with reasonable timeout for contention
    var pool = try HandlerPool.init(allocator, .{}, handler_code, "<handler>", 8, 0);
    defer pool.deinit();

    const thread_count: usize = 16;
    const iterations: usize = 25;

    var errors = std.atomic.Value(u32).init(0);
    var completed = std.atomic.Value(u32).init(0);

    const ThreadCtx = struct {
        pool: *HandlerPool,
        allocator: std.mem.Allocator,
        errors: *std.atomic.Value(u32),
        completed: *std.atomic.Value(u32),
    };

    const Worker = struct {
        fn run(ctx: *ThreadCtx) void {
            const method = ctx.allocator.dupe(u8, "GET") catch {
                _ = ctx.errors.fetchAdd(1, .acq_rel);
                return;
            };
            const url = ctx.allocator.dupe(u8, "/") catch {
                ctx.allocator.free(method);
                _ = ctx.errors.fetchAdd(1, .acq_rel);
                return;
            };
            var request = HttpRequestOwned{
                .method = method,
                .url = url,
                .headers = .empty,
                .body = null,
            };
            defer request.deinit(ctx.allocator);

            var i: usize = 0;
            while (i < iterations) : (i += 1) {
                var response = ctx.pool.executeHandler(request.asView()) catch {
                    _ = ctx.errors.fetchAdd(1, .acq_rel);
                    continue;
                };
                response.deinit();
                _ = ctx.completed.fetchAdd(1, .acq_rel);
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    var contexts: [thread_count]ThreadCtx = undefined;
    for (0..thread_count) |i| {
        contexts[i] = .{
            .pool = &pool,
            .allocator = allocator,
            .errors = &errors,
            .completed = &completed,
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&contexts[i]});
    }
    for (threads) |t| t.join();

    // Verify results - primary goal is no crashes under contention
    const error_count = errors.load(.acquire);
    const completed_count = completed.load(.acquire);
    const total = error_count + completed_count;

    // All requests should be accounted for (either completed or errored)
    try std.testing.expectEqual(thread_count * iterations, total);
    // At least some requests should succeed (proves pool works under contention)
    try std.testing.expect(completed_count > 0);
    // acquire_timeout_ms is 0 and each request acquires once, so PoolExhausted is the
    // only legitimate failure and the pool counts one exhaustion per returned error.
    try std.testing.expectEqual(pool.exhausted_count.load(.acquire), @as(u64, error_count));
}

test "prepared evaluation caches bytecode and reload refuses an any annotation in virtual source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const refused_type = "function handler(req: Request): Response { const value: number = \"ok\"; return Response.text(value); }";
    try std.testing.expectError(error.SoundModeViolation, HandlerPool.initPreparedEval(allocator, .{}, .{ .code = refused_type }, "<inline>", 2, 0));
    const source = "function handler(req: Request): Response { const value: string = \"ok\"; return Response.text(value); }";
    var pool = try HandlerPool.initPreparedEval(allocator, .{}, .{ .code = source }, "<inline>", 2, 0);
    defer pool.deinit();
    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);
    {
        var response = try pool.executeHandler(request.asView());
        defer response.deinit();
        try std.testing.expectEqualStrings("ok", response.body);
    }
    try std.testing.expect(pool.cache.count() > 0);
    {
        var first = try pool.acquireWorkerRuntime();
        defer first.deinit();
        var second = try pool.acquireWorkerRuntime();
        defer second.deinit();
        try std.testing.expect(pool.cache.hits.load(.monotonic) > 0);
        try std.testing.expectEqual(@as(u64, 1), pool.cache.hits.load(.monotonic));
        try std.testing.expect(!pool.cache_disabled.load(.monotonic));
    }
    const refused_source = "function handler(req: Request): Response { const later: any = 1; return Response.text(\"never\"); }";
    _ = try pool.reloadSourceGeneration(refused_source, "<inline>", null, null, null);
    try std.testing.expectEqual(@as(usize, 0), pool.cache.count());
    try std.testing.expectError(error.UnsupportedAnyType, pool.executeHandler(request.asView()));
    _ = try pool.reloadSourceGeneration("function handler(req: Request): Response { return Response.text(\"reloaded\"); }", "<inline>", null, null, null);
    var response = try pool.executeHandler(request.asView());
    defer response.deinit();
    try std.testing.expectEqualStrings("reloaded", response.body);
}

test "prewarm initializes distinct slots when max_size >= 2" {
    const allocator = std.testing.allocator;
    var pool = try HandlerPool.init(
        allocator,
        .{},
        "function handler(req: Request): Response { return Response.text('warm'); }",
        "<prewarm-distinct>",
        2,
        0,
    );
    defer pool.deinit();

    // Both slots must be allocated and initialized during prewarm (slot 0 compiles
    // into cache, slot 1 loads from cache on a distinct runtime).
    try testing.expectEqual(@as(usize, 2), pool.pool.getSize());
    try testing.expectEqual(@as(usize, 2), pool.pool.getAvailable());
    try testing.expectEqual(@as(u64, 1), pool.cache.hits.load(.monotonic));
    const slot0 = pool.pool.slots[0].load(.acquire) orelse return error.TestExpectedPooledRuntime;
    const slot1 = pool.pool.slots[1].load(.acquire) orelse return error.TestExpectedPooledRuntime;
    try testing.expect(slot0 != slot1);
    try testing.expect(slot0.user_data != null);
    try testing.expect(slot1.user_data != null);
}

test "bytecode cache serializes handlers larger than 64 KiB dynamically" {
    const allocator = std.testing.allocator;

    // Build a handler with 8 distinct 10 KiB string constants (each under the
    // u16 single-string serialization limit, > 80 KiB total serialized bytecode)
    // so serialization exceeds the old 64 KiB stack buffer.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, "function handler(req: Request): Response { const parts = [");
    const digits = "01234567";
    for (digits, 0..) |d, idx| {
        if (idx > 0) try src.append(allocator, ',');
        try src.append(allocator, '"');
        try src.append(allocator, d);
        try src.appendNTimes(allocator, 'a', 10 * 1024 - 1);
        try src.append(allocator, '"');
    }
    try src.appendSlice(allocator, "]; return Response.text(String(parts.length)); }");

    var pool = try HandlerPool.init(allocator, .{}, src.items, "<large-bytecode>", 2, 0);
    defer pool.deinit();

    // Slot 0 serialized > 64 KiB bytecode into cache; slot 1 loaded it as a cache hit.
    try testing.expectEqual(@as(usize, 1), pool.cache.count());
    try testing.expectEqual(@as(u64, 1), pool.cache.hits.load(.monotonic));

    var request = HttpRequestOwned{
        .method = try allocator.dupe(u8, "GET"),
        .url = try allocator.dupe(u8, "/"),
        .headers = .empty,
        .body = null,
    };
    defer request.deinit(allocator);

    var response = try pool.executeHandler(request.asView());
    defer response.deinit();
    try testing.expectEqualStrings("8", response.body);
}
