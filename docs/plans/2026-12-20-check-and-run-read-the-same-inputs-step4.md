# Check and run read the same inputs, step 4, 2026-12-20

Status: revision 2, after a Fable review and a Codex astra review. The owner
approved Decisions 14 to 16 (option (a)) on 2026-12-21. This is next-steps
Step 4, which the owner scheduled on 2026-12-18 (Decision 1 (a)). It takes
over unit U3 of the
[2026-12-05 improvements plan](2026-12-05-1033-refactor-zttp-mece-improvements-plan.md#u3-bind-source-execution-to-checked-bytes)
("bind source execution to checked bytes"), whose prerequisite `FR-S2` is
done. The plan DAG ring is `SI`.

## Findings

Two read-only research agents traced the source at `dd2a85ba`. The lead read
each load-bearing site again, and the reviews checked each claim. Probes:
`~/.handoffs/ZTTP/step4-probe/` and `~/.handoffs/ZTTP/step4-probe2/`.
Reviews: `~/.handoffs/ZTTP/step4-codex-review.md` and the Fable report in the
session record.

1. Entry bytes. `zttp serve <file>` checks the path
   (`serve_policy_analyzer.checkServeSource` gives the path to
   `runCheckOnlyWithOptions`, which reads the file) and then `Server.init`
   reads the file again (`server.zig`, `.file_path` arm). `zttp test` and
   `serve --replay` load the entry through `handler_loader.load`, with a
   100 MiB cap (10 MiB elsewhere). `-e` already shares its bytes. A `--watch`
   reload reads once and checks those bytes before it swaps. A `--watch`
   start reads the entry three times and checks it twice: `seedInitialProof`
   (`live_reload.zig`) reads and checks again, also without `--prove`, and
   installs the contract and policy from that third read, while the pool runs
   the bytes of the second read. D-022 records the gap.
2. Import bytes. The check reads each local import from disk at least twice:
   the module graph reader, then the fault scan
   (`precompile_imports.ImportedFile`, keyed by `resolveCheckImportPath`,
   not by the graph resolver). The fault scan keeps one visited set per direct
   import, so a shared descendant can be read more often. The runtime reads
   each import from disk again for each runtime that it builds
   (`HandlerInstance.compileAndRunFileImports`, `readFilePosixForGraph`). A
   graph with local imports, also type-only imports, is never cached, so
   prewarm, slot fill, recycle (a 64 count by default), panic, and generation
   bump each read again, and `--lifecycle ephemeral` reads at each request.
   The test runner and replay build a `HandlerInstance` per case or trace
   group through `LoadedHandler.loadInto`, outside the pool.
3. Check settings. `CheckContext.options` (`check_context.zig`) gives the
   schema, the policy, and `requiredProperties`. `zttp check`, serve, and the
   watch reload use it. `zttp doctor` and the pre-check of `zttp test`
   (`cli_doctor.runDoctorAnalyzerForProject`) pass the schema and the policy
   only. Every supported property is in the default profile, so only a
   narrow `Proof` capsule separates the verdicts. Probe (lead,
   `step4-probe2`): `"requiredProperties": ["read_only"]`, a handler that
   declares `Proof<Response, "cost_bounded">` and calls `cacheSet`.
   `zttp check` exits 1 with ZTS000 "requiredProperties requires properties
   that the handler does not prove: read_only". `zttp doctor` exits 0 with
   "Doctor: OK". The doctor output prints counts, and the `zttp test` failure
   sections omit ZTS000, so both need output changes too.
4. `zttp test` checks twice when its pre-check passes: the doctor pre-check,
   then `serveCommand --test`, which runs `checkServeSource` on a new read.
5. Expert check settings. REPL `/check` and `/specs`
   (`common.checkJsonOutcome`), `common.runProductionCheck`, and
   `zts_expert_holes` pass the schema and the policy, not
   `requiredProperties`. `/specs` also needs an output change to show ZTS000.
   The veto (`aggregate_proof.prove`) checks `requiredProperties` with its own
   call, on root 0: the resolved project `entry` when it exists, else the
   first changed file. The rule is absolute; it does not compare with the
   baseline. No test compares an expert verdict with `zttp check`. No case of
   the codegen corpus sets `requiredProperties` (0 of 131 testdata files);
   the replay effect is not measured.
6. The check applies `requiredProperties` to the file that it receives. Probe
   (lead): `zttp check src/helper.ts` on a helper module gives ZTS000, and
   also ZTS500 and ZTS611, so the check refuses a helper root anyway.
7. Existing seams. `CheckOptions.import_reader` feeds the module graph, the
   fault scan, and the refusal reread in `appendImportRefusal`. The graph runs
   before the fault scan. `ModuleGraph.buildWithReader` and
   `buildPreparedEval` take a `SourceReader` with a `.contextual` arm
   (`build` takes a plain function). The pool borrows `handler_code` for one
   generation, `ensureRuntime` and `reloadSourceGeneration` hold
   `runtime_init_mutex`, and the server keeps the previous generation alive
   until the next reload. `ModuleGraph` owns a copy of each source. The
   `zttp-runtime` binary links no `zts_cli`.

## Target

- Each command that runs a source handler reads the entry once. The check
  and the runtime use those bytes and the same entry path string.
- The check captures the bytes of each local import. Each runtime of that
  generation builds its module graph from the captured bytes, in the server,
  the test runner, and replay.
- `zttp check`, serve, watch, `zttp test`, `zttp doctor`, and the expert
  checks take their settings from one owner, `CheckContext`.
- Embedded and appended artifacts, `zttp-runtime`, and the embedding API keep
  their own path. They carry bytecode that acceptance checks, or they have no
  analyzer (D-022, runtime layer).

## Units

The units run one at a time on local `main`. Each unit first adds a test
that reproduces its defect through a public surface (a CLI command, the
server, or a `pub` function of a package root) and records that the test
failed before the fix. Tests assert observed bodies, exit codes, and output,
not call counts. Each commit follows a passing `bash scripts/verify.sh` on an
empty `ZIG_LOCAL_CACHE_DIR`. If the `test-expert-app` replay changes, the
unit waits for the `D-W2` window (D-012). Budgets are not measured; the
ring OF units used 133 to 158 calls.

| Unit | Owner | Budget | Needs | Work |
|---|---|---|---|---|
| U1 | Sonnet | 140 calls | none | One checked entry per command |
| U2 | Sonnet | 160 calls | U1 | Runtimes build from the checked import bytes |
| U3 | Sonnet | 60 calls | U1 | `zttp doctor` and `zttp test` use the check settings |
| U4 | Sonnet | 80 calls | U3 | The expert checks use the same settings |
| U5 | Lead | docs | U1 to U4 | Record the rule in D-022 |

### U1: one checked entry per command

- A new carrier, `CheckedSource`, in `packages/runtime/src/`, holds the entry
  path, the entry bytes, and an import set (empty in U1). The serve check
  reads the entry once and returns it with the verdict. `ExecutionSpec`,
  `ServerConfig`, `LoadedHandler`, and the pool carry it. `Server.init`,
  `test_runner`, and `replay_runner` use its bytes and do not read the path.
  `handler_loader.load` of a file path goes, with its 100 MiB cap.
- On the CLI side, the `.file_path` arm of the handler source becomes a
  checked arm, so a CLI path that runs a source handler without a
  `CheckedSource` does not compile.
- The check and every runtime use the identical entry path string, because
  import keys derive from its directory. `-e` uses one name in both.
- A `--watch` start installs the contract and the policy from the start
  check. `seedInitialProof` neither reads nor checks the entry again.
- `zttp test` runs one check. It keeps the "Pre-test check failed" heading
  and sections, printed from that result, and gives the `CheckedSource` to
  the test runner.
- Keep the paths in diagnostics, the 10 MiB cap, and the read-failure
  messages. Keep `-e`, inline, embedded, and appended sources as they are.
- Acceptance, each red before the fix:
  - `server_test.zig`: call the `pub` serve check on a file, rewrite the file
    with a new body, run `Server.init` and one request; the body is `old`.
  - `test_runner.run` and `replay_runner.run` with an `ExecutionSpec` built
    the same way run `old`.
  - Watch start: after the start check, rewrite the entry with a different
    route; the installed contract matches the served bytes.
- Checks: `zig build test-cli`, `zig build test-server`,
  `zig build test-zruntime`, `zig build smoke-v1`, then `verify.sh`.

### U2: runtimes build from the checked import bytes

- A capture `ImportReader` wraps the disk reader during the serve check. It
  keys each file by the graph resolver's normalized path, so the fault-scan
  path form maps to the same entry. The first read of a file fills the set;
  each later read of that file in the same check returns the stored bytes.
  The graph must run before the fault scan; a test pins that order.
- `HandlerInstance` builds its graph with `buildWithReader` or
  `buildPreparedEval` and a `SourceReader.contextual` that serves only from
  the set. The adapter returns a copy, because `ModuleGraph` owns its
  sources. When a set is present, a path outside it refuses the runtime build
  with an error that names the path (Decision 15). Without a set
  (`zttp-runtime`, the embedding API), the disk reader stays.
- The pool swaps the set pointer inside `reloadSourceGeneration`, under both
  mutexes, together with `handler_code`. The previous set lives with the
  previous generation. A reload checks the new entry and its imports into a
  new set before it swaps. The test runner and replay get the set through
  `LoadedHandler`.
- Memory: one copy of the imports per generation, plus one transient copy
  per runtime build.
- Acceptance, each red before the fix:
  - `zttp serve --lifecycle ephemeral` on a handler with an import: request
    1 returns `old`, the test rewrites the import, request 2 returns `old`.
  - `zttp test` with two cases and a replay with two trace groups, with the
    import rewritten between them: both run `old`.
  - A valid `--watch` reload changes `old` to `new`; a refused reload keeps
    `old` and prints the diagnostic of `zttp check`.
  - An inner reader that records paths (the `TracingImportReader` pattern)
    shows one disk read of each imported file per check.
  - The existing test that pins the fault scan's own read through a test
    reader stays green.
- Checks: as U1, plus `zig build test-precompile`. Run `zig build bench` once
  before and after, on the same host load, and record both numbers.

### U3: `zttp doctor` and `zttp test` use the check settings

- `cli_doctor.runDoctorAnalyzerForProject` takes its settings from
  `CheckContext.options`, so it includes `requiredProperties`.
- The doctor output and the `zttp test` failure sections show the ZTS000
  line.
- Acceptance: on the `step4-probe2` project, `zttp doctor` exits 1 and
  prints the `requiredProperties` line, and `zttp test` stops before its
  fixtures with the same line. Before the fix, `zttp doctor` exits 0.
- Checks: `zig build test-cli`, `zig build smoke-v1`, then `verify.sh`.

### U4: the expert checks use the same settings

- `common.checkJsonOutcome`, `common.runProductionCheck`, and
  `zts_expert_holes` take their settings from `CheckContext`, through one
  helper in `tools/common.zig`. `/check` and `/specs` show the ZTS000 line.
- The veto keeps its baseline rule and its root-0 property check
  (Decision 14).
- Acceptance: on the `step4-probe2` project, `zttp check`, REPL `/check`, and
  `/specs` all refuse with the `requiredProperties` line. Before the fix,
  `/check` accepts. The offline replay stays green; if it changes, the unit
  waits for `D-W2`.
- Checks: `zig build test-standin`, offline `zig build test-expert-app`,
  then `verify.sh`.

### U5: record the rule in D-022

- D-022 states the strengthened rule: the check and the runtime use one read
  of the entry and its local imports. Remove the sentence about separate
  reads. Record the Decision 16 behavior. Update `docs/user-guide.md` and
  `docs/internals/architecture.md` where they describe the reads. Check the
  website wording if a public claim changes.

## Decisions for the owner

- **Decision 14: scope.**
  - (a) U1 to U5 as above (recommended).
  - (b) U1 to U3 and U5 only; U4 waits for the `D-W2` window.
  - (c) U1 to U5, and the veto also checks `requiredProperties` on each
    changed file. Not recommended: the veto rule is absolute and a helper
    never proves a handler property, so the veto would refuse each change set
    that touches a helper.
  - (d) U1 to U5, and `CheckContext` applies `requiredProperties` only when
    the target is the project entry. Not recommended: it changes `zttp check`
    output, and finding 6 shows that the check refuses a helper root anyway.
- **Decision 15: a runtime import that the check did not read.** (a) Refuse
  the runtime build with an error that names the path (recommended; the
  2026-12-05 plan specifies it). (b) Read it from disk and print a warning.
- **Decision 16: `--watch` and an import outside the watched paths.** The
  watcher covers `src`, `zttp.json`, the static directory, and the policy
  file, or the directory of a lone handler. Today an edit to an import outside
  them (`../shared/x.ts`) loads without a check at the next runtime build.
  After U2 it loads only at the next entry edit or restart. (a) Record that
  behavior in D-022 and the user guide (recommended; smaller, and safer than
  today). (b) U2 also watches each path of the accepted import set.

## Out of scope

- The graph compile per runtime build (a graph with imports is not cached).
  U2 removes the disk reads, not the compile.
- `zttp build` and the artifact paths.
- The SQL schema file and `zttp.json`. The check reads them through
  `CheckContext`, and the runtime does not run them as code. D-022 will name
  only the handler source and its local imports.
- The other check callers in gates and tests that pass no project on purpose.

## Progress

| Unit | Result | Commit | Check |
|---|---|---|---|
| U1 | `CheckedSource` carries the entry bytes from the serve check to `Server.init`, the test runner, and replay; `HandlerSource.file_path` became `checked_file`; the `--watch` start installs the start check; `zttp test` runs one check (now with `requiredProperties`); `-e` is `<eval>` in the server; the lead added a `Server.start` line that clears the borrowed policy view after the pool copies it; four tests failed before the fix (filtered); 96 calls | `019df0d8` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
| U2 | `ImportSet` keeps the import bytes that the check read (`CaptureReader` through `CheckOptions.import_reader`, one normalized key per file); `RuntimeConfig.imports` borrows it, and `HandlerInstance` builds its graph only from it; a path outside it refuses the runtime build (Decision 15); the pool swaps it with the code, and a watch reload moves a new set into the new generation; six tests failed before the fix (filtered); the bench numbers (50.2 and 57.7 ms at different load, no A/A) measure no effect, because the bench does not reach the import path; the lead removed a debug loop from a test; 133 calls | `44c69f52` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
| U3 | `zttp doctor` takes its check settings from `CheckContext`, so it refuses an unproven `requiredProperties` name (it printed "Doctor: OK"); `formatDriverDiagnostics` prints the ZTS000 lines for the proof card, the doctor failure row, the `zttp test` pre-test report, and the `zttp build` spec-failure report; `zttp check` output is unchanged; the smoke-v1 doctor assertion failed before the fix (unfiltered); 39 calls | `77f0cf93` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
| U4 | `common.checkOptions` gives every expert check the settings of `zttp check` from `CheckContext`: `zts_check`, `pi_specs_status`, `zts_expert_holes`, and the production check behind `pi_repair_plan`, `pi_goal_check`, and `zts_expert_narrow`; correction 2026-12-21: `edit_simulate` still omitted `requiredProperties`, so "every expert check" was wrong; SI-U6 of the [Wave 2 window plan](2026-12-21-wave-2-window.md) fixes it; `/specs` adds a `diagnostics` array only when a ZTS000 line exists, so its plain output is unchanged; the veto keeps its root-0 property check (Decision 14); the expert replay is unchanged (R7c census 244 cases, 0 differences); four tests in `test-expert-app` failed before the fix (unfiltered); 48 calls | `154439d1` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
| U5 | D-022 records the one-read rule, the refusal of an unread import (Decision 15), and the `--watch` behavior (Decision 16); `docs/cli.md` and `docs/internals/architecture.md` describe it; `docs/user-guide.md` does not describe the reads, so it did not change; the website commit `5048e65` in `../ZTTP-WEBSITE` adds the "On main, not released" section | `76e58703` | `zig build check-spine`, `zig build test-doc-links`, and `zig build test` passed on an empty cache |
