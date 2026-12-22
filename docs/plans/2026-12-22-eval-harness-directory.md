# Plan: one directory for the evaluation harness (ring EH)

Status: done on 2026-12-22. The owner approved it the same day (Decision 32 (a)). The units ran
in the order EH-E1, EH-E2, EH-E3.

Source: next-steps Decision 4 (a) of 2026-12-18: "move the evaluation harness
out of `packages/pi` into its own package or build root, with no behavior
change". The Wave 2 window closed at `16ce53a9`, so Decision 20 (a) lets this
work start.

## Goal

A reader of `packages/pi` can tell the shipped expert code from the
evaluation and recording harness, and a test keeps the two apart. No
behavior changes: the replay, the recorded corpus, `docs/evidence.json`, the
step names, and the test count stay the same.

## Findings

Two read-only research passes on 2026-12-22 (Opus). The lead checked the
items that decide the shape against the code.

1. The harness is about 18.7k lines in `packages/pi/src`: `simulator/`
   (14 files, 7,288 lines, and the 18-case corpus in `simulator/testdata/`),
   `standin/` (2,842 lines), `expert_codegen_record.zig` (3,467),
   `expert_codegen_eval.zig` (928), `expert_eval.zig`,
   `expert_evidence_identity.zig`, `expert_security_probes.zig`,
   `providers/cassette_client.zig` and `providers/cassette_record.zig`, and
   the test roots `standin_tests.zig`, `standin_range_tests.zig`,
   `recorder_smoke_tests.zig`, `cassette_tests.zig`, `simulator_tests.zig`,
   `mlx_e2e_test.zig`, and `mlx_e2e_runner.zig`.
2. The shipped closure of `app.zig` (89 files) reaches one candidate file:
   `loop.zig` imports `expert_codegen_types.zig` and uses `DraftQuality` in
   the turn result (checked: `loop.zig` lines 17, 242, 273). That file stays.
3. `test_support/` (362 lines) is test-only, but about 20 shipped pi files
   import it in their test blocks. It stays.
4. One test edge goes from shipped pi code into the harness: `repl.zig`
   imports `expert_codegen_eval.zig` for `locateZttpBinary`, which its card
   tests use to run the installed `zttp` binary (checked: lines 2814, 2945).
5. The harness imports about 25 pi files by relative path (`loop.zig`,
   `transcript.zig`, `turn.zig`, `agent.zig`, `registry/registry.zig`,
   `text_buffer.zig`, the providers, and others). Zig refuses a relative
   import outside the root directory of a module. So a separate package can
   reach these files only through a named module that pi exports, and that
   module must be the only one rooted in `packages/pi/src` in each binary.
6. Gates key on package names: `tooling/production_branch_metric.zig`
   (`packageForPath` returns `UnknownPackage` for a new directory),
   `tooling/module_boundary_gate.zig` (`consumer_packages`), and the release
   version lists (`scripts/release.sh`, `tooling/release_version.zig`).
   A directory move inside pi touches none of them.
7. Text references that a move breaks (the compiler does not see them):
   - code strings: `packages/runtime/src/proof_ratchet.zig` (census root and
     the `pi_testdata` prefix of 7 skip rows), `expert_codegen_record.zig`
     (the two recording roots);
   - gates: `scripts/check-residual-guards.sh`, `scripts/canonical-owners.allow`
     (`simulator/recorder.zig`), the four exclusions in
     `scripts/check-docs-drift.sh`;
   - spine-checked: three `binds:` paths in
     `docs/solutions/conventions/difference-is-not-the-claim-and-a-probe-must-compile.md`,
     and four `#symbol` anchors in three historical plan files
     (`2026-11-07-control-flow-determinism-plan.md`,
     `2026-11-14-expert-contract-card-plan.md`,
     `2026-11-14-expert-result-card-plan.md`);
   - docs and skills: the D-012 binds, `docs/internals/cassette-recording.md`,
     `docs/internals/testing.md`, `packages/pi/README.md`, `AGENTS.md`,
     `docs/plan_dag.md` Files cells, `.claude/skills/zttp-models/SKILL.md`
     (`.agents/skills` links to it), 57 lines in 8 solution notes, and
     comments in `cassette_record.zig`, `guard_catalog.zig`, `precompile.zig`,
     and `scripts/unseeded-rules.allow`.
8. Facts that make the move safe: the corpus identity hashes
   workspace-relative seed paths, not repository paths
   (`expert_evidence_identity.zig`); the recorded corpus files hold no
   `packages/pi` string; no mutant table row names a harness file or a
   harness test; the evidence options attach to the step name
   `test-expert-app`, which does not change.

## Decision 32: the shape

- (a) One directory inside pi, `packages/pi/src/eval/`, and a test that keeps
  shipped pi code out of it. (Recommended: it gives the reader one place and
  a checked boundary, it needs no new module surface, and it leaves the
  package-keyed gates alone.)
- (b) A separate package `packages/eval/`. pi exports a named module over
  about 25 internal files and `test_support/`, and five package-keyed gates
  and the release lists gain the package. Not recommended: the harness uses
  pi internals in depth, so the export opens those internals to every
  consumer, and the move adds parts for no behavior gain.
- (c) No move. Add only the boundary test, with the harness files named in
  it. Not recommended: the reader still finds the harness spread over
  `src/`, `src/providers/`, and five top-level test roots.

The owner chose (a) on 2026-12-22. The units below implement (a).

## Units

| Unit | Model | Budget | Needs | Gate | Scope |
|---|---|---|---|---|---|
| EH-E1 | Sonnet | 120 calls | none | `verify.sh` | Move the harness into `src/eval/` and fix every reference |
| EH-E2 | Sonnet | 40 calls | EH-E1 | `verify.sh` | The eval boundary test and the pi area invariant |
| EH-E3 | Lead | 15 calls | none | `verify.sh` | The two cleanups from the W2 reviews |

The budgets are plan limits, not measurements. For scale: W2-P8b changed 59
files and used about 213 calls. The units run one at a time on local main.

### EH-E1: the move

- `git mv` into `packages/pi/src/eval/`: `simulator/` (with `testdata/`),
  `standin/`, `expert_codegen_record.zig`, `expert_codegen_eval.zig`,
  `expert_eval.zig`, `expert_evidence_identity.zig`,
  `expert_security_probes.zig`, `providers/cassette_client.zig`,
  `providers/cassette_record.zig`, and `standin_range_tests.zig`.
- The test roots stay in `src/`, because the root directory of a module
  bounds its relative imports: `tests.zig`, `cassette_tests.zig`,
  `simulator_tests.zig`, `recorder_smoke_tests.zig`, `standin_tests.zig`,
  `mlx_e2e_test.zig`, and `mlx_e2e_runner.zig`. Move the body of a root that
  holds tests (`standin_tests.zig`, `recorder_smoke_tests.zig`,
  `mlx_e2e_test.zig`) into `eval/`, and keep a root that imports it. If a
  body cannot move without a new module import, keep it in `src/` and record
  why.
- Stay in pi proper: `expert_codegen_types.zig` (shipped) and
  `test_support/` (shared with pi unit tests).
- Update each reference of finding 7. Replace the four historical `#symbol`
  anchors with links pinned to tag `v0.28.0`, so the records keep their
  meaning. Keep the GitHub links pinned to a tag as they are.
- Do not change a step name, a test name filter, a build option, or a
  recorded file. `git diff -M` shows renames; content changes are import
  paths and path strings only.
- Acceptance, each on a new empty cache with `DEEPSEEK_API_KEY` unset:
  - `zig build test --summary all` passes, with the same passed and skipped
    counts as before the move (measure both);
  - `zig build test-expert-app -Devidence-publish=true` passes, and
    `git diff --exit-code docs/evidence.json` shows no change;
  - `zig build test-proof-ratchet` passes with 0 differences and 17 named
    skips;
  - `test-standin`, `test-simulator`, `test-cassette`, and
    `test-recorder-smoke` pass;
  - `zig build check-spine` and `zig build test-doc-links` pass;
  - `bash scripts/verify.sh` passes.

### EH-E2: the boundary test

- A new test file `packages/pi/src/test_support/eval_boundary.zig`, imported
  by `tests.zig` beside `lockdown.zig`. It reads each `.zig` file under
  `packages/pi/src` outside `eval/`, resolves each relative `@import`, and
  fails on an import that lands in `eval/`. It names the file and the import.
- Permitted: the test roots of EH-E1, and one edge, `repl.zig` to
  `eval/expert_codegen_eval.zig` (the card tests run the installed `zttp`
  binary through `locateZttpBinary`). An exception that matches nothing
  fails.
- The test asserts floors on its input: the count of scanned files and of
  `eval/` files is at least the count measured at implementation.
- Probe: add an import of `eval/standin/defect_seeds.zig` to `loop.zig`,
  confirm the test fails and names it, then remove the import. Record the
  result in the commit message.
- `packages/pi/AGENTS.md` states the invariant ("shipped pi code imports
  nothing from `src/eval/`") and names the test. Run
  `zig build check-spine -- --write` if the generated areas block changes.

### EH-E3: two cleanups (lead)

- `contract_builder.zig` `expectedTypeForHole`: the search loop keeps the tag
  it matched, so the second `getTag` and its `else` arm go.
- `packages/pi/src/tools/zts_expert_holes.zig` lines 57 to 66: the comment
  mixes the discovery history from before SI-U4 with the current
  `CheckContext.load` call. Check each sentence against the code and keep
  only what holds.
- No mutant row matches these lines (checked: the two
  `contract-builder-hole-*` rows of `precompile_mutants.zon` match other
  lines), so the gate is `verify.sh`.

## Out of scope

- A separate package (Decision 32 (b)).
- Any change to the recorder, the replay, the corpus, or `docs/evidence.json`.
- Splitting `tests.zig`, the root of `test-expert-app`, into a pi root and a
  harness root. The step name keys the evidence options, the D-012 gate, and
  the commands in the docs.

## Progress

| Unit | Result | Commit | Checks |
|---|---|---|---|
| EH-E1 | 431 paths staged, 199 renames: `simulator/` (with the corpus), `standin/`, five `expert_*` files, `standin_range_tests.zig`, and the cassette client and recorder move into `eval/`; the bodies of `standin_tests.zig`, `recorder_smoke_tests.zig`, and `mlx_e2e_test.zig` move into `eval/`, and their roots in `src/` hold only `comptime { _ = @import(...) }` (a `test {}` block adds one test to each count); moved code changes only in its imports; the text references of finding 7 follow; four historical `#symbol` anchors link to tag v0.28.0; found, not changed: `zig build test-simulator` does not compile before or after the move (`evidence_options` reaches only the `test-expert-app` root); the commit message lost its check lines to a tilde in an `awk` path, so this row carries them; Sonnet, about 57 calls (budget 120) | `8094498f` | lead, one new empty cache, no DeepSeek key: `zig build test --summary all` rc=0 (224/224 steps, 10039/10044 passed, 5 skipped, equal to the baseline); `test-expert-app -Devidence-publish=true` rc=0 and `docs/evidence.json` unchanged; `test-proof-ratchet`, `test-standin` (9/9), `test-cassette` (537/537), `test-recorder-smoke`, `test-doc-links`, `check-spine`, `test-module-boundary` rc=0; `test-simulator` rc=1 (the existing compile error); `verify.sh` rc=0 (1348 s for the whole run) |
| EH-E2 | `test_support/eval_boundary.zig` (imported by `tests.zig` beside `lockdown.zig`) reads each `@import` string through `std.zig.Tokenizer`, resolves it against the importing file's directory, and fails on an import from outside `eval/` into it; permitted: the six test roots and the `repl.zig` edge to `eval/expert_codegen_eval.zig`; a permitted entry that matches nothing fails as stale; floors 102 files outside and 27 inside `eval/`; two small tests pin the token scan and the path resolution; `packages/pi/AGENTS.md` names the harness and states the invariant, and `check-spine --write` regenerated the root areas line; the lead replaced the copied file reader with `Dir.readFileAlloc`; Sonnet, about 42 calls (budget 40) | `f0591938` | probes: an import from `loop.zig` into `eval/` fails and names `loop.zig` (implementer, and the lead after the reader change); a renamed `repl.zig` entry fails as stale (implementer); lead, new empty cache: `zig build test --summary all` rc=0 (224/224, 10042/10047, 5 skipped: baseline plus 3), `check-spine` rc=0, `verify.sh` rc=0 (1123 s for the whole run) |
| EH-E3 | `expectedTypeForHole` yields the type from its one search loop: the second `getTag`, its switch and `else` arm, and `held_by` go; the `zts_expert_holes.zig` comment no longer says "Discovered, not null" beside a call that passes `null` | `851cb3de` | lead, new empty cache: `test-proof-swallow` rc=0; `zig build test --summary all` rc=0 (10042/10047, 5 skipped); `verify.sh` rc=0 (897 s for the whole run) |
