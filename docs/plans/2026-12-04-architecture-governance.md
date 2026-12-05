# Architecture governance

Status: converged 2026-12-04. The owner asked for incremental, verified reduction of
architectural entropy, run without a stop between rounds. 34 rounds landed. Each item that is
still in the pool is deferred, rejected, pending owner, or after FR. The owner chose to merge
(Decision 1), so I fast-forward local `main` to the branch after each landed batch.
Branch: `governance/entropy`, in the worktree `.claude/worktrees/governance`, made from local
`main` at `4ee6ab3f`. Nobody pushes.

This file owns the task pool, the progress record, and the decisions that wait for the owner.
`docs/decisions.md` stays the one registry of standing decisions. The table "Owner of each
fact" in `docs/internals/architecture.md` stays the one map of canonical owners.

## Rules for each round

1. A round removes a second implementation, migrates every caller, and deletes the old code in
   the same commit. A round does not add a layer without a caller migration.
2. A round does not edit the files of the open Foundation reset units (T4-5 to T4-7, T3, S2,
   S3b, S4, S7, F5) when that unit has not started. A finding inside those files goes to the
   pool with the tag `after FR`.
3. A round does not move model-visible output (D-012), stored data readers (D-017), the kernel
   independence (D-005), or `docs/ts-restrictions.md`.
4. A behavior change that a user can observe waits for an owner decision, except a defect fix
   with a failing test first.
5. Each commit passes `bash scripts/verify.sh` with `DEEPSEEK_API_KEY` unset and the private
   cache `/tmp/zttp-gov-cache`.
6. Each canonical owner gets an anti-regression check when a gate can express the rule.

## Architecture map (2026-12-04)

Packages and dependency direction, from `build.zig`, `build/`, and each package `build.zig`:

| Layer | Package | Imports |
|---|---|---|
| 0 | `zttp-sdk`, `proof-checker` | nothing (proof-checker is the D-005 leaf) |
| 1 | `modules` | `zttp-sdk` |
| 2 | `zts` tiers: base, contracts, engine, compiler | lower tiers only, gated by `test-zts-layering` |
| 3 | `tools` (`project_config`, `zts_cli`) | `zts`, `proof-checker` |
| 4 | `pi` | `zts`, `zts_cli`, `project_config` |
| 5 | `runtime` (`zttp`, `zttp-runtime`) | `zts`, `proof-checker`, `project_config`, `zts_cli`, `pi` |

No package cycle exists. `scripts/module-boundary.allow` (54 rows) gates which `zts` internal
modules each consumer reaches. Inside packages, the scan found 62 two-file import cycles. Most
are a split file and its facade that import each other.

The six read-only scans of 2026-12-04 covered shared utilities, configuration and CLI parsing,
errors and output, module boundaries, gates and tooling, and data formats. Their findings are
the pool below. A finding is "confirmed" only after the lead read the code.

## Task pool

Value: H (removes a defect or a drift that already happened), M (removes a duplicate with
callers), L (cleanup). State: `open`, `running` (an implementer works on it), `prepared <commit>` (committed in a
worktree, waits to land), `done` (landed; the commit is in Progress), `pending owner`, `after FR`,
`rejected` (with the reason).

### Documentation and gates

| Id | Finding | Value | State |
|---|---|---|---|
| F4 | Six docs give self-extract format 7. S1 moved `FORMAT_VERSION` to 8 at `455c738a`, and no gate caught it | H | done (round 1) |
| G1 | `zts-graph-gate import-graph` has no caller: no step, script, or doc | M | done (round 3) |
| G2 | Three tools check the text of `scripts/release.sh` | M | done `6f33e8f4` |
| G3 | Four build files hold the same `add` helper; 21 `.filters` arguments do nothing | L | done `4729254d` |
| G4 | `check-kernel-safety.sh` and `kernel_safety_gate.zig` repeat the file floor of `kernel-leaf` | M | done `74b69935` |
| G5 | Seven shell gates parse Zig registries with awk | M | deferred: each of the seven gates asserts an input floor and fails closed when a registry format moves; a Zig port rewrites about 1000 shell lines and fixes no found defect |
| G6 | No gate stops a new second implementation of an owned fact | H | done `68363f0e`; rule `fd-full-write` added at `6e9505c8` |

### Configuration and CLI

| Id | Finding | Value | State |
|---|---|---|---|
| C1 | `zttp serve` outside a project binds 8080; a project and `zttp init` use 3000 | H | done `65d89614` (P1 a): `project_config.default_port` is the one default |
| C2 | `requiredPropertyProblem` exists in `project_config.zig` and in `pi/src/aggregate_proof.zig`; D-021 names `project_config` | M | done |
| C3 | `zttp` command metadata is in `dev_cli.commands` and in the static text of `cli_help.zig`; the text drifted | M | done `2244156c` |
| C4 | `zts` and `zttp` each map the same usage errors; the no-project message differs | M | done `7ed921f6` |
| C5 | `$HOME/.zttp` is built in four places with three empty-HOME behaviors | M | done `4a18a5f6`; confirmed defect: an empty HOME aborted `zttp auth` and put the signing key pair in the current directory |
| C6 | Five environment wrappers treat a blank value in three ways | M | done `4a18a5f6` |
| C10 | The outbound fetch timeout and size limit have defaults in two files | L | done `347563cb` |
| C8 | `zts --version` prints to stderr; `zttp version` prints to stdout | M | done `2f742f95` (P6 a) |

### Errors and output

| Id | Finding | Value | State |
|---|---|---|---|
| E1 | About eight text renderers for one diagnostic; some drop the ZTS code | M | after FR (S2) |
| E6 | Seven write-all helpers for a file descriptor; `trace.writeAll` is unused and can loop | M | done `0c67ab03` |
| E7 | Two `console` builtins print the same value differently | M | done `b2c5e74d`: the runtime copy is deleted; the engine `builtins/console.zig` stays, because census C1 binds the analyzer `console.log` sink row to that global |
| E9 | Exit code 2 has five meanings | M | done `a9c56bc1` and `75d2a691`: one exit-code table in `docs/cli.md`; each per-command code stays; every usage error exits 1, and `zttp expert` flag errors moved from 2 to 1 |
| E11 | `zttp verify` used `std.http.Client` with no deadline and hung on a silent server (confirmed by a test) | H | done (round 2) |
| E12 | `TraceRecorder.flush` in `trace.zig` does not retry after EINTR and makes no progress when `write` returns 0; best-effort single writes in `incident_log.zig` and `security_logger.zig` can truncate a log line; `capabilities.zig` refuses a short stderr write | L | done `1e890321`: `trace.zig`, `security_logger.zig`, and `capabilities.zig` use `writeAllFd`; `incident_log.zig` keeps one write, because one write under O_APPEND keeps a line whole across pooled runtimes |
| E13 | `zttp verify` starts its deadline after name resolution, so a slow resolver is not bounded (review F-3) | L | rejected: DNS is out of scope by design (section 2 of `docs/plans/2026-09-23-m4-t1b-connect-deadline-design.md`); std `getaddrinfo` cannot be interrupted |

### Data formats

| Id | Finding | Value | State |
|---|---|---|---|
| F1 | Two writers and two readers of the trace lines; the readers disagree on overflow | M | done `a1a5f59b`; confirmed defect: an out-of-range `seq` was read as 0 |
| F2 | Eight diagnostic JSON writers with two field namings | M | pending owner (P4, D-012) |
| F3 | `ledger.readLastSessionSummary` reads the journal without the typed decoder | M | rejected: `decodeEnvelope` accepts a journal record only at the current `schema_version`, and the ledger reads summaries of every version (D-017) |
| F5 | `verify_cli.zig` spells the attestation route and claim keys outside `attest/` | M | done: E11 moved the route; `verify_cli.zig` reads the header name, digest prefix, and claims through `attest/`; the rest is help text and literal test fixtures |

### Modules and utilities

| Id | Finding | Value | State |
|---|---|---|---|
| M1 | `runtime/src/engine_adapter.zig` only forwards calls; it exists for a shell gate on 3 files | M | done `5adf424d` (P5 b): the rule moved from `check-runtime-purity.sh` into `module_boundary_gate.zig` |
| M2 | `handler_contract.zig` re-exports 55 names of `contract_types.zig` | M | rejected: the re-exports are the facade of an earlier file split; a migration changes about 40 files and no coupling |
| M3 | Unused re-exports: 4 names of the `zts` root internal tier, `jwt_auth` in `engine_root.zig` | L | done `5392651a` |
| U1 | `module_spec_render.zig` and `handler_analyzer.zig` write raw control bytes into JSON (probable defect) | H | done `56e4453a` |
| U1b | `handler_analyzer.zig` builds `static_body`, which only a `pipeline_tests.zig` assertion reads | L | after FR |
| U2 | `repair_validator.zig` judges assignments differently from `canonicalize.zig` (probable defect) | H | rejected: a deliberate independent re-derivation; no reachable difference found by reading |
| U3 | Twelve JSON string escapers; `json_utils.writeJsonString` is the owner | M | done `513d54ef` |
| U4 | Ten length-framed hash helpers; the bytes are stored or golden | M | done `cefbd813`: ten identical u64 big-endian frames (with `model_request.zig`) use one `zts-base` owner, `framed_hash.zig`; `bytecode_cache.zig` (u32 little-endian) and `proof-checker` (D-005) keep their own; the new file needs one row in the FR file `scripts/zts-tiers.allow` |
| C11 | Three test helpers override an environment variable: `pi` `EnvOverride`, `tools` `HomeGuard`, and `runtime` `pr_gate.HomeOverride`; the last does not unset HOME on restore when HOME was unset | L | done `f749cff5`: `EnvOverride` moves to `project_config`; `HomeGuard` and `pr_gate.HomeOverride` are deleted; rule `env-override`; review fix `17166b89` |
| E14 | Four `pi` copies of `nowUnixMs` and `proof_ledger.defaultNowMs` read the real-time clock themselves; the pi copies ignore the `clock_gettime` return code; the owner `compat.realtimeNowMs` exists | L | done `67df7a17`: callers use `zts.realtimeNowMs() catch 0`; rule `wall-clock`; review fix `17166b89` |
| E15 | `zttp ledger` sends no usage error to the shared owner `zts_cli.exitOnUsageError`, so an unknown subcommand or argument prints a Zig error trace with absolute source paths | M | done `2dd57e51` |
| E16 | `zts module-spec-render --check` prints a Zig error trace when `docs/virtual-modules/README.md` is missing (found by the P3 census) | L | open: a maintainer command that runs from the repository root, where the file exists |
| U5 | Nine one-line identifier predicates (`isIdentStart`, `isIdentChar`) | L | rejected: two rules (Zig source without `$`, JS text with `$`) in five packages and two gate executables; each copy is one line |
| U6 | Six four-line `containsString` loops over a string list | L | rejected: the only shared owner, `json_utils`, is not cohesive for a list check, and one owner would add four cross-package imports for four lines |

## Decisions that wait for the owner

Each decision has a recommended option. Work on other items continues.

On 2026-12-04 the owner chose the recommended option of each decision ("as recommended").

- P1 (C1, default serve port): (a), done at `65d89614`.
- P5 (M1, engine adapter): (b), done at `5adf424d`.
- P6 (C8, version output stream): (a), done at `2f742f95`.
- P4 (F2, diagnostic JSON field names): waits for the D-012 re-record window.
- P2 (E7, console output): the owner chose "measure first". The measurement changes the
  question. `zttp check` and `zttp serve` refuse `console.log` in a handler with ZTS629 and
  exit 1, so no admitted source reaches either builtin. The analyzer still models
  `console.log` as a flow sink (73 references in `flow_checker_tests.zig`, 2 in
  `rule_registry.zig`). New options: (a) delete both runtime implementations
  (`runtime_console.zig`, `builtins/console.zig`) and their install, keep the analyzer rows,
  and require `test-expert-app` unchanged; (b) keep both. Recommendation: (a), because no
  user source can reach the code. On 2026-12-05 the owner chose (a). Done at `b2c5e74d`, in a
  narrower form: deleting the engine `builtins/console.zig` failed census C1 in
  `flow_interp.zig`, which requires the analyzer `console.log` sink row to name an engine
  global. Removing that row would remove the advertised secret-in-log rules (D-012). So only
  the runtime copy and its install are deleted, and `scripts/zts-tiers.allow` is unchanged.
- P3 (E9, exit codes): option (a) as approved breaks two documented codes, so it waits for
  the owner again. The earlier finding listed five meanings of exit code 2 and missed that
  `docs/cli.md` documents two of them for CI: `check` exits 2 for warnings only, and
  `zttp proofs gate` exits 2 when a declared capsule fails. `zttp expert --print` exits 2
  for an exhausted veto, `zttp replay` for an invalid fixture, and `zttp help <unknown>`
  exits 1 for a usage error. New options: (a) keep each documented per-command code, write
  one exit-code table in `docs/cli.md`, and make each usage error exit 2; (b) the full
  split: 2 only for a usage error, `check` warnings-only moves to 3, and the gate, replay,
  and print-mode outcomes move off 2. Recommendation: (a), because (b) breaks every CI
  script that reads the `check` exit code. On 2026-12-05 the owner chose (a).
- P3-b (usage-error exit code): a probe of 20 usage errors showed that each already exits
  1, so the note above about `zttp help <unknown>` was wrong. Exit 2 for a usage error would
  also make `zttp check --typo` look like "warnings only" to CI. Options: (a) keep usage
  errors at exit 1 and record the rule in the table; (b) move them to 2 except for `check`.
  The owner chose (a). The P3 census then found one exception: a `zttp expert` flag error
  exited 2. It now exits 1 (`75d2a691`). The table is `a9c56bc1`.

## Progress

| Round | Ids | Commit | Evidence |
|---|---|---|---|
| 1 | F4 | `08aadef4` | `check-docs-drift.sh` passes, and fails when one doc says format 7; `verify.sh` exit 0 |
| 2 | E11 | `fe82e44c` | the new loopback test failed with a 30 s timeout before the fix; unfiltered `test-cli` 765 passed, 1 skipped, 0 failed; `verify.sh` exit 0 |
| 3 | G1 | `a2565db4` | `import-graph`, its Tarjan report, and the unresolved-import list that only it read are deleted (330 lines); `verify.sh` exit 0 |
| 4 | C2 | `1e0c6784` | `project_config.requiredPropertyProblem` serves check, build, deploy, and the expert; the pi copy is deleted; `verify.sh` exit 0 in 1533 s |
| 5 | U1 | `56e4453a` | module spec strings go through `json_utils.writeJsonString` and the local escaper is deleted; `verify.sh` exit 0 in 1807 s |
| 6 | U3 | `513d54ef` | `json_utils.writeJsonStringContent` escapes for zts, http rendering, and pi; the copies are deleted; `verify.sh` exit 0 in 1755 s |
| 7 | C10 | `347563cb` | each outbound fetch default has one owner; `verify.sh` exit 0 in 359 s (all 11 routes ran; unchanged zts steps came from the cache) |
| 8 | M3 | `5392651a` | five zts re-exports that nothing reads are deleted; `verify.sh` exit 0 in 1693 s |
| 9 | C4 | `7ed921f6` | `zts` and `zttp` share one analyzer usage-error handler; `verify.sh` exit 0 in 636 s |
| 10 | G3 | `4729254d` | `Context.addHostGate` wires each native host gate; `verify.sh` exit 0 in 133 s (11 routes; unchanged steps from the cache) |
| 11 | G2 | `6f33e8f4` | `tooling/release_script.zig` is the one checker of `release.sh`; `verify.sh` exit 0 in 147 s (11 routes) |
| 12 | C3 | `2244156c` | `help --all` text owns each `zttp` listing line; `verify.sh` exit 0 in 311 s |
| 13 | E6 | `0c67ab03` | one full-write loop for a file descriptor, `file_io.writeAllFd`; `verify.sh` exit 0 in 1456 s |
| 14 | C5, C6 | `4a18a5f6` | one reader for HOME paths and blank environment values; `verify.sh` exit 0 in 1207 s |
| 15 | G6 | `68363f0e` | `canonical_owners_gate` fails on a second implementation of an owned fact; `verify.sh` exit 0 in 136 s (11 routes) |
| 16 | F1 | `a1a5f59b` | `trace.parseTraceLine` is the one reader of a trace line; an out-of-range integer is refused; `verify.sh` exit 0 in 1385 s |
| 17 | E6 follow-up | `6e9505c8` | rule `fd-full-write` checks raw descriptor writes; `verify.sh` exit 0 in 132 s (11 routes) |
| 18 | review | `e436e02d` | U1 and F1 review fixes, each test failed first; `verify.sh` exit 0 in 1413 s |
| 19 | R1 | `152ee489` | gate holes from the first review are closed; `verify.sh` exit 0 in 140 s (11 routes) |
| 20 | R2 | `a4f75b76` | the verify deadline and HOME test fixes; `verify.sh` exit 0 in 1207 s |
| 21 | G4 | `74b69935` | the kernel safety gate lists its own sources; the shell script is deleted; `verify.sh` exit 0 in 142 s (11 routes) |
| 22 | E12 | `1e890321` | three best-effort writes use `writeAllFd`; `verify.sh` exit 0 in 1561 s |
| 23 | U4 | `cefbd813` | nine sites and `model_request.zig` use `zts.framed_hash`; two endianness mutants of the owner each fail `zig build test`; `verify.sh` exit 0 in 1357 s |
| 24 | review | `c871bb43` | two E12 texts corrected (the `flushBuf` writer comment and the `incident_log.zig` row reason); `verify.sh` exit 0 in 307 s |
| 25 | C11 | `f749cff5` | `project_config.EnvOverride` is the one test helper; `HomeGuard` and `pr_gate.HomeOverride` are deleted; `verify.sh` exit 0 in 1366 s |
| 26 | E14 | `67df7a17` | four `pi` copies of `nowUnixMs` are deleted; callers use `zts.realtimeNowMs`; `verify.sh` exit 0 in 344 s |
| 27 | review | `17166b89` | `EnvOverride.restore` does not allocate, `set` reports a `setenv` failure, and `realtimeNowMs` widens before it multiplies; each host test failed first; `verify.sh` exit 0 in 1308 s |
| 28 | P6 | `2f742f95` | `zts --version` prints on stdout; the new `test-expert-golden` check failed first (the line was on stderr); `verify.sh` exit 0 (11 routes) |
| 29 | P1 | `65d89614` | `project_config.default_port` is the one default port, 3000; the new test failed first ("expected 3000, found 8080"); `verify.sh` exit 0 in 1866 s |
| 30 | P5 | `5adf424d` | `module_boundary_gate.zig` checks the three server files; three new tests failed first; a probe import in `server.zig` fails the gate; `verify.sh` exit 0 in 140 s (11 routes) |
| 31 | E15 | `2dd57e51` | `zttp ledger` usage errors go through `zts_cli.exitOnUsageError`; two new `test-expert-golden` checks failed first (stderr held a Zig error trace); `verify.sh` exit 0 in 3473 s (11 routes) |
| 32 | P3-b | `75d2a691` | a `zttp expert` flag error exits 1; the new check failed first ("exited with code 2"); `verify.sh` exit 0 in 414 s (11 routes) |
| 33 | P3 | `a9c56bc1` | one exit-code table in `docs/cli.md` (18 rows, each from a probe or a named test); `docs/reliability.md` links to it; `verify.sh` exit 0 in 519 s (11 routes) |
| 34 | P2 | `b2c5e74d` | `runtime_console.zig` and its install are deleted; census C1 kept the engine console; `verify.sh` exit 0 in 2456 s, and 462 s after landing (11 routes) |

## Independent review (2026-12-04)

Codex astra read the refactor and gate commits. Fable read the commits that change behavior. Both
read the code at the tip of the prepared chain and ran nothing.

| Finding | Disposition |
|---|---|
| Codex 1: the version-claim check misses "the certificate is schema N" | R1 |
| Codex 2: U1 turned an allocation failure into `WriteFailed` | fixed at `e436e02d`, test failed first |
| Codex 3, 4: G2 accepts an `echo` of `gh release create`, and a route name with a suffix | R1 |
| Codex 5: the `http-client` needle misses `std.http.Client = .{` | R1 |
| Codex 6: the copy row of `recorder.zig` calls a production write loop a test double | R1 |
| Fable F-1: a connect timeout in `zttp verify` prints `request failed: Timeout` | R2 |
| Fable F-2: a host with one silent address can fail `zttp verify` (probable) | R2, confirm first |
| Fable F-3: name resolution is outside the verify deadline | E13 |
| Fable F-4: the HOME tests leave HOME empty for later tests on macOS (measured) | R2 |
| Fable F-5: `TraceRecorder.flush` keeps its own loop | E12 |
| Fable F-6: the journal append now fails with `WriteFailed`; no caller matches the old name | accepted |
| Fable F-7: a lone minus sign in a trace integer was refused | fixed at `e436e02d`, test failed first |
| Fable F-8: HOME is trimmed; the Hugging Face cache accepts a relative HOME | accepted: no real HOME ends in a space, and the cache path is not a `.zttp` path |

## Second review (2026-12-04): G4, E12, U4

Codex astra compared each U4 site with its parent, argument by argument, and ran nothing. Fable read G4
and E12, and built and ran the kernel safety gate by hand.

| Finding | Disposition |
|---|---|
| Codex: no U4 site changes a hashed byte | none needed; two endianness mutants of the owner each fail `zig build test` |
| Codex: the `framed-hash` needle misses a renamed `length`, a line break in the call, an alias, and an untracked file | accepted: a literal needle is a tripwire, not a proof |
| Fable: G4 has no defect; it fails closed outside a repository, in a subdirectory, and with no `git` | none needed |
| Fable 1 (probable): after EINTR on a pipe whose reader stalled, `writeAllFd` blocks again, so shutdown waits for a second signal | accepted: std `writeAll` also retries EINTR, and `RESETHAND` makes the second signal end the process |
| Fable 2: the `flushBuf` comment names one writer; `deinit` also writes after the join | fixed at `c871bb43` |
| Fable 3: the `incident_log.zig` row says one write keeps a line whole; a short write truncates it | fixed at `c871bb43` |
| Fable: `docs/solutions` says 367 functions in 16 files; the gate now counts 266 in 13 | accepted: the solution records the count at the time it was written |

## Third review (2026-12-04): C11, E14

Codex astra read both commits and ran nothing.

| Finding | Disposition |
|---|---|
| Codex 1: `EnvOverride.restore` allocates; when that allocation fails, HOME keeps the test value for later tests | fixed at `17166b89`; the test failed first (HOME stayed at the test path) |
| Codex 2: `EnvOverride.set` ignores a `setenv` failure; the deleted `pr_gate` helper returned an error | fixed in the same commit; the test failed first (`set` returned success for `ZTTP_BAD=NAME`) |
| Codex 3: `compat.realtimeNowMs` multiplies `ts.sec` before it widens to i64, so a 32-bit target traps; the deleted copies widened first | fixed in the same commit; no host test can run a 32-bit `timespec` |
| Codex: E14 keeps every value and type on 64-bit targets; the four `wall-clock` copy rows are true | none needed |
