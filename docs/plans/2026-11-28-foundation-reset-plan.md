# Foundation reset plan

Status: revision 2, approved by the owner on 2026-11-28 ("as recommended": option (a) of R1, R2, and R3).
Unit status and dependencies: [plan DAG](../plan_dag.md).
Base: local `main` at `5f74f5a7`.

Revision 2 folds in a Fable review (14 findings) and a Codex astra fact-check (10 findings) of
revision 1. The section "Review record" at the end gives the disposition of each finding.

## Authority

On 2026-11-28 the owner answered "as recommended" to Decisions 1 to 6 of the foundation
reset proposal. The answer selects option (a) of each decision:

1. Scope: the test, defect, and structure units now; each feature removal decided on its own.
2. F1: `zttp serve` runs the strict check.
3. F2: a scripted in-memory model client replaces the stand-in HTTP server.
4. F3: one JSON evidence record, checked by the replay, replaces the evidence publishing stack.
5. F4: remove the `proofs` subverbs `watch`, `badge`, and `export`, the TUI proof card, the
   `prove-behavior` command, the `edit-simulate` command, and the autoloop.
6. F5 and F6: the model-visible expert features and the interaction surface wait for the
   next re-record window.

Research after that answer changed two F4 items. Decisions R1 and R2 at the end of this plan
ask the owner again. The owner chose (a) of both: the TUI card and `proofs watch` stay.

What approval of this revision authorizes: the units marked "ready" in the unit table. The
units marked "design" (T3 file units, S2, S3b, S4, F3) get a written design in this plan
first. Fable and Codex astra review each design before its dispatch. The lead reports each
design to the owner, who can stop it.

## Standing constraints

- D-004: the interpreter stays the only execution path.
- D-005: `packages/proof-checker` stays independent and a leaf. No unit edits it.
- D-006: CHECK keeps its separate imported-file fault traversal and its reader paths.
- D-012: no unit moves model-visible output. The offline replay in `zig build test-expert-app`
  is the gate. A unit that must move model-visible output stops and reports. That work joins
  F5. Frozen texts include the tool descriptions in `pi_goal_candidate.zig` and
  `zts_expert_canonicalize.zig`, and `semanticsHash()` in `semantics.zig`.
- D-017: stored user data keeps a reader after its writer leaves: old contracts, session
  journals and their event kinds, and ledgers.
- A unit that fixes a defect writes the failing test first. The commit message records that
  the test failed without the fix.
- A unit that strengthens a test adds a T2 row whose `killed_by` list names the new test, and
  shows that the old test did not kill it.
- A literal expected value states the rule that justifies it: a row of
  `docs/ts-restrictions.md`, a section of `docs/verification.md`, or a spec section. When the
  present output disagrees with that rule, the unit reports a defect and does not pin it.
- Each unit runs `bash scripts/verify.sh` before its commit, with an empty private
  `ZIG_LOCAL_CACHE_DIR`, and with `DEEPSEEK_API_KEY` unset.
- A unit that deletes or adds a `zig build` step updates `agents.json` and
  `build/step_coverage.zig` in the same commit, and runs `zig build check-spine` after `git add`.
- A unit that changes user-visible behavior adds a `CHANGELOG.md` entry under `[Unreleased]`.
- Units run in sequence on local `main`. Two units run in parallel only in worktrees made from
  local `main` by hand, and only when their file sets are disjoint.
- An executor stops at its turn budget and hands back changed files, check results, and open
  items. It does not hand back file contents or full logs.

## Measurements

M1 (serve refuses strict errors). Probe: in `handler_instance.zig`, `pipeline.resolve` ran with
`.strict = true`, and a strict error returned `error.SoundModeViolation`. `-e` stayed untyped.
`zig build test` with an empty cache took 728 s and failed 117 of 11,896 tests in 5 of 219
steps. `test-cli` failed 52 tests (server, pool, replay, and test-runner fixtures). The example
`examples/handler/feature-probes.ts` failed 9 of 9 of its tests. This count is a lower bound,
because typed `-e` adds ZTS601 for each untyped virtual source.

`test-zruntime` under M1 did not fail. It hung. The test "resolved scope outside policy denies
before the socket" waited 2 h 09 min at 0% CPU in `TestHttpServer.join`, while its server
thread waited in `accept` for a request that never came. After the kill, the build runner
restarted the test binary, and "a denial names the guard, not the request's own bytes" hung in
the same place. Only `finish` sends the wake-up connection, and `join` waits without a bound.
A test that cannot get its request must fail, not hang. F1b fixes this first.

With a `join` that sends the wake-up connection, `test-zruntime` under M1 failed 119 of 382
tests in 37 s with a warm cache, and 116 of those report `error.SoundModeViolation`. The
control run, with the waking `join` and without M1, passed. `smoke-v1` under M1 passed in 25 s.
Both counts keep `-e` and inline source untyped, so they are lower bounds for F1d.

M2 (Fable's boolean mutant). In `bool_checker.zig`, `requireBoolean` returned true for every
typed operand. `zig build test-zts` failed 9 of 3,895 tests in 357 s with an empty cache. All 9
are in `pipeline_tests.zig`. None of the 126 tests in `bool_checker.zig` failed.
`zig build test-diagnostic-corpus` failed in 502 s: seven bad cases reported no diagnostic,
and ZTS100 and ZTS101 became uncovered.

The M1 and M2 logs are local files under `/tmp` on the lead's machine. They are not kept.

## Units

| Unit | Model | State |
|---|---|---|
| A0 baseline | Opus | ready |
| T2 analyzer mutants | Sonnet | ready |
| T1a zts oracles | Sonnet | ready |
| T1b tools oracles | Sonnet | ready |
| T1c runtime and pi oracles | Sonnet | ready |
| D1 literals inside types | Sonnet | ready |
| D1b literals inside template types | Sonnet | ready (owner Decision 1 (a), 2026-11-30) |
| D2 argument collector | Sonnet | ready |
| C1 unreferenced declarations | Sonnet | ready |
| S1 AOT fast path | Sonnet | ready |
| S5 one Result classifier | Sonnet | ready |
| F4a to F4d CLI removals | Sonnet | ready |
| F2 scripted model client | Sonnet | ready |
| F3 one evidence record | Opus, then Sonnet | design |
| F1a, F1b1, F1b2, F1c serve fixtures | Sonnet | ready |
| F1d serve runs the check | Opus, then Sonnet | design (owner Decision F1-1 (b), 2026-12-01) |
| T4a measurement, T4-0, T4-1 to T4-7 frontend verdicts | Opus, then Sonnet | ready (owner Decisions T4-1 to T4-3, T4-0-1, and T4-0-2 (a), 2026-12-02) |
| T3a fixture typing and count | Opus | ready |
| T3 file units | Sonnet | design |
| S2 one driver | Opus, then Sonnet | design |
| S3a specialization measurement | Opus | ready |
| S3b one specialization rule | Sonnet | design |
| S4 boolean lattice | Sonnet | design |
| S7 one copy of each lexical rule | Sonnet | ready |
| V1 adversarial review | Opus, Fable, Codex | ready |
| V2 docs and decisions | Sonnet | ready |

Order: A0; T2; T1a, T1b, T1c, D1, D1b, with D2 and C1 beside them; S1; S5; F4a to F4d; F2; F3;
F1a, F1b1, F1b2, F1c, F1d; T4a, T4-0, T4-1 to T4-7; T3a and the T3 file units; S2; S3a; S3b; S4; S7; V1; V2.

## Phase A: tests and defects

### A0. Baseline (Opus)

Record at `5f74f5a7`: the exit status and duration of `bash scripts/verify.sh`, the test count
of `zig build test`, and the names of the arithmetic benchmarks in `zig build bench`.
Budget: 10 tool calls.

Result: `bash scripts/verify.sh` exited 0 in 2,329 s with an empty cache. Another session's
browser tests ran at the same time, and the load average rose from 9 to 27, so this time is not
a quiet-host figure. `verify.sh` prints no test count. The M1 run of `zig build test`, at the
same base with an empty cache and no test change, ran 11,896 tests with 4 skipped. In
`packages/runtime/bench/benchmark.zig`, `intArithmetic` is the arithmetic benchmark.
`recursion`, `forOfLoop`, and `functionCalls` also run number operations.

### T2. Committed mutants for the analyzers (Sonnet)

Goal: a mutant table that shows, for each production branch of the analyzers, which named
tests catch its mutant.

The existing runner (`packages/tools/src/proof_checker_mutants.zig`, table
`proof_checker_mutants.zon`, step wiring in `build/proof_gates.zig`) copies one package and runs
`zig test`. That method cannot build `packages/zts`, which has five build roots with build-time
imports. Generalize the runner:
- A table names its copy root (the tracked repository files) and its command (a list of
  `zig build` steps). One cache directory serves all runs of one table, because Zig keys the
  cache by content.
- A row is `{id, file, old, new, killed_by, equivalent}`. `killed_by` is the literal list of
  test names that must fail.
- The runner reads the failed test names from the step output. A row is killed only when every
  name in `killed_by` failed. A failed step with no failed test name is `no_compile`, and the
  row is invalid. A timeout is an error, not a kill. An `old` text must match exactly once.
- A survivor fails the gate unless the row has an `equivalent` reason. A killed equivalent row
  fails the gate.
- Write an early return as `if (true) return;`, because Zig refuses unreachable code after a
  plain `return`.
- The step `test-analyzer-mutants` is a manual route, as `test-proof-checker-mutants` is.
  Add it to `agents.json`.

First rows, one for each production branch:
- `bool_checker.zig`, `requireBoolean`: replace
  `break :blk checker.env.isAssignableTo(inferred, checker.env.pool.idx_boolean);` with
  `break :blk true;`. `killed_by`: the nine `pipeline_tests.zig` tests that M2 observed.
- `handler_verifier.zig`, `reportTypedAbsentReads`: `if (true) return;` at entry.
- `pipeline.zig`, `CheckedModule.init`: delete `flow.scopes = resolved.parsed.scopes;`.
- `strict_checker.zig`, `StrictChecker.check`: `if (true) return 0;` before the walk, or the
  form that its return type needs.
For each of the last three rows, run the mutant first, and put the observed failing test names
in `killed_by`. A row with no failing test is a survivor: record it as an open item for T1 or
T3, with a temporary `equivalent` text that starts with `OPEN:`.

Acceptance: `zig build test-analyzer-mutants` runs every row and reports each row by id;
`zig build test-proof-checker-mutants` still passes. Record the time per row with a warm cache.
T1 sets its row count from that time. Budget: 70 tool calls.

### T1. Exact oracles (Sonnet, three units)

Each unit replaces the named assertions with the literal expected list or value, under the
oracle rule in the standing constraints. Each changed test gets a T2 row that the old test did
not kill.

T1a, `packages/zts`:
- `pipeline_tests.zig`: 20 lines of the form `> 0)`, `>= 1)`, or `!= 0)`. This file is the
  only suite that kills the M2 mutant.
- `parser/root.zig` and `parser/parse.zig`: 14 parse calls whose result the test discards with
  `catch {}` or `catch 0`, and 43 rejection blocks that assert `hasErrors` and no code. Assert
  the refusal and the exact diagnostic code.
- `http.zig`, test "cached status text matches canonical lookup": assert the literal cached
  set 200, 201, 204, 301, 302, 400, 401, 403, 404, 500.
- T5 in the same unit: delete one copy of each identical pair. In `bool_checker.zig`:
  "sound: if (0) fails", "sound: if string fails", "sound: if undefined fails". In
  `parser/trivia.zig`: "a single newline between declarations is not a blank run". In
  `type_checker.zig`: "predicate position: a module-level function declaration predicate is
  admitted and narrows".
The 11 absence-only lines in `strict_checker.zig` move to the T3 file unit for that file,
because T3 rewrites its fixtures.
Gate: `zig build test-zts`. Budget: 80 tool calls.

T1b, `packages/tools/src/precompile_check_tests.zig`: 21 assertions of the form `> 0`, `>= 1`,
or `!= 0`. Examples: "formatProofCard: strict canonical diagnostics are visible in text mode"
(the source gives exactly one ZTS604) and "runCheckOnlyFromSource keeps diagnostics off stderr
in test mode" (the source gives ZTS600 and ZTS629). Gate: `zig build test-precompile`.
Budget: 50 tool calls.

T1c, runtime and pi:
- `packages/runtime/src/build_command.zig`, test "a handler that does not always return is not
  accepted": today it asserts nothing when compile fails with any error, or succeeds without
  proof evidence. Assert the exact refusal that `docs/verification.md` requires for a handler
  that does not always return.
- `packages/runtime/src/runtime_http.zig`, test "the egress allowlist is case-insensitive on
  the host": the assertion runs only when a violation exists. Assert the exact return value.
- `packages/pi/src/test_support/lockdown.zig`: a missing scan root fails the test.
Gates: `zig build test-cli`, `zig build test-zruntime`, `zig build test-expert-app`.
Budget: 40 tool calls.

### D1. Literals inside types (Sonnet)

Defect, reproduced at `5f74f5a7` with `zts check`:
- `type T = "a\q" | "b";` passes. A value literal gets ZTS013.
- `type T = 017 | 2;` passes, and `const s: T = 17` is accepted. A value literal gets ZTS012.
- `type T = "\x41"; const s: T = "A";` gives ZTS200, although both strings are equal.
- A `match` over `"\x41"` in the type with the arm `"A"` gives ZTS216 and ZTS603: a false
  refusal, not an unsound accept.
- `const s: "c" = "a\nb\"q"` prints the decoded value without escapes, so the ZTS200 text
  holds a real line break.

Cause: `type_syntax_parser.zig` reads a string literal type as raw text between the quotes,
and `type_syntax_lowering.zig` passes that raw text to `addLiteralString`. The value side is
decoded. `literalEquals` in `type_pool.zig` compares bytes. The number path accepts the legacy
octal form. The literal type printer writes decoded bytes without escapes.

Steps:
1. Add each probe above as a `tests/corpus` case. Write each golden with
   `zig build diagnostic-corpus-write -- NAME`, confirm that it shows the defect, and raise
   `minimum_cases` in `diagnostic_corpus_gate.zig`.
2. Decode and validate type literals with `decodeStringLiteralContent` in
   `type_syntax_scan.zig`, which reports ZTS013 and ZTS045 through
   `Parser.unescapedStringOrDiagnostic`. Refuse a legacy octal number type with ZTS012 by the
   rule of `Parser.numericFault`.
3. Make the literal type printer escape a string literal as the source form writes it.
4. Regenerate the goldens and confirm the new verdicts. A good case also enters the inputs of
   `bytecode_identity_golden.zig`; regenerate that golden if it moves.

Gates: `zig build test-diagnostic-corpus`, `zig build test-ts-restrictions`,
`zig build test-zts`, `zig build test-bytecode-identity`, and the replay in
`zig build test-expert-app` (the D-012 gate). Budget: 60 tool calls.

### D1b. Literals inside template types (Sonnet)

The D1 review found that a template literal type keeps the raw text of its literal parts.
The owner chose a follow-up unit on 2026-11-30 (Decision 1 (a)).

Defect, reproduced at `c7a81212` with `zts check`:
- `` type T = `a\x41`; const s: T = "a\\x41"; `` passes: an unsound accept, because the type
  is the string `"aA"`.
- `` const s: T = "aA" `` with the same type gives ZTS200: a false refusal.
- `` type T = `a\q`; `` passes. A value literal gets ZTS013.

Cause: `stepTemplate` in `type_syntax_parser.zig` scans a literal part with no escape
handling, so an escaped backtick or an escaped `${` probably ends the part early (not yet
probed). The `.template` arm of `type_syntax_lowering.zig` adds the raw part text. The
`.t_template_literal` printer in `type_pool.zig` writes the parts without escapes.

Steps:
1. Probe the escaped backtick and the escaped `${` forms and record the result.
2. Add a `tests/corpus` case for each defect, write each golden, confirm that it shows the
   defect, and raise `minimum_cases`.
3. Make the scanner skip the byte after a backslash. Check and lower each literal part with
   `decodeStringLiteralContent`, with the D1 refusal kinds (ZTS013, ZTS045).
4. Make the template printer write each literal part under the closed escape set, with `` \` ``
   for a backtick and `\$` for a `$` before `{`.
5. Regenerate the goldens and confirm the new verdicts.

Gates: the D1 gates. Budget: 50 tool calls.

### D2. Argument collector leak (Sonnet)

`packages/tools/src/zts_cli.zig` has its own `collectArgs`. On an append failure it frees the
outer list and leaks the duplicated strings. `precompile_args.zig` has a `collectArgs` that
frees both, and `zts_cli.zig` already imports `precompile_args`. Write an allocation-failure
test through the public collector first. If a test cannot build a `std.process.Args`, record
that in the commit, and test the shared element-copy step instead. Then delete the
`zts_cli.zig` copy and call the shared one. The runtime copy in `cli_shared.zig` is out of
scope. Gates: `zig build test-zts-cli`, `zig build test-precompile`. Budget: 25 tool calls.

### C1. Unreferenced declarations (Sonnet)

Delete four declarations with no reference: `PolicyFormatError` in `self_extract.zig`,
`entryFileImports` in `precompile_graph_check.zig`, `loadPreparedEvalWithCaching` in
`handler_instance.zig`, and `Parser.decodeUnicodeEscape` in `parser/parse.zig`. Delete the two
orphan reason blocks in `scripts/manual-scripts.allow`. Gate: `zig build test`. Budget: 20
tool calls.

### T4. Frontend tests assert verdicts (Sonnet)

`packages/zts/src/typed_frontend_tests.zig` has 177 tests and 470 references to the private
`type_store`. Keep its 23 allocation-failure sweeps. Replace the store-shape assertions (12
`len > 0` comparisons in 8 assertions) and the tests that assert only store shape with
`tests/corpus` cases or literal check results. First add T2 rows for the verdicts that these
tests reach, so that no verdict loses its only test. New good corpus cases enter the
bytecode-identity inputs, and the corpus floor rises. Gates: `zig build test-zts`,
`zig build test-diagnostic-corpus`, `zig build test-bytecode-identity`,
`zig build test-analyzer-mutants`. Budget: 80 tool calls.

#### T4 design (lead, 2026-12-02)

Where this design and the T4 paragraph above disagree, this design applies. The measurement
record is [2026-12-02-t4a-frontend-test-classification.md](2026-12-02-t4a-frontend-test-classification.md).

Measurement T4a at `a987929e`. A research agent classified the 177 tests. The lead then
checked its open questions with `zts check`.
- 26 tests inject allocation failures: 18 run `checkAllAllocationFailures`, and 8 inject one
  failure. The count of 23 above matches neither set. T4 keeps all 26.
- 35 tests assert only a verdict, 59 assert a verdict and store content, and 15 assert other
  facts. T4 keeps these 109 tests. It removes only the `len > 0` assertions in their helpers.
- 42 tests assert only parser store content. This design calls them STORE tests. T4 replaces
  each one.
- The `len > 0` comparisons are 12, in 8 assertions, as counted above.
- A T2 row can name only a Zig test, because the runner reads the failed test names of
  `test-zts`. So each verdict that a STORE test reaches gets a Zig test that asserts a literal
  check result. A check test goes in `pipeline_tests.zig` and reuses `withSession`,
  `expectOneMismatch`, `expectNoTypeDiagnostic`, and `expectOneMissingField`. A front-end
  accept or refusal reuses `expectNamesResolve` and `expectUndeclaredNameAt` in
  `typed_frontend_tests.zig`. A corpus case adds a user-visible record or a bytecode-identity
  input. It does not replace the Zig test.
- The check accepts a keyword as a type alias name and as a generic parameter name. The name
  then replaces the literal type. After `type true = number;`, the check accepts
  `const v: true = 1`. In `function f<true>(x: true): true`, the call `f<string>("x")` returns
  a string. `docs/ts-restrictions.md` did not cover these names.
- The check refuses `type null` and `type undefined` with ZTS019, as `docs/ts-restrictions.md`
  says. STORE test 5540 pins only the accept of the bare parser.
- `zts check` refuses an `import type` from a missing file with ZTS063. The front end binds the
  name without a read, so `expectNamesResolve` can test the binding in process.

Owner decisions on 2026-12-02, option (a) for each:
- T4-1: replace all 42 STORE tests in sub-units T4-1 to T4-6, about 60 calls each.
- T4-2: fix unit T4-0 refuses keyword type names before T4-1 starts.
- T4-3: for each STORE test whose data no output reads, the sub-unit runs the mutant against
  the new tests. If no check test fails, the sub-unit deletes the STORE test and adds the row
  with an `equivalent` text that starts with `OPEN:` and names the field.
- T4-0-1: the code is ZTS067, the rule "a reserved word as a value name" extended to type names.
- T4-0-2: the rule covers `type` declaration names and generic parameter names.

Item OT1: a generic parameter named like an ambient type also replaces it.
In `function f<string>(x: string): string`, the call `f<number>(1)` returns a number. A `type`
declaration of that name gets ZTS019. The decisions above do not cover generic parameters with
ambient names. In a generic `type` alias, a parameter named `true` does not replace the
literal: `type Box<true> = { v: true }` keeps the literal `true`.
The owner chose option (a) of Decision OT1 on 2026-12-02: unit T4-0b refuses such a parameter
with ZTS019, as for a declaration. T4-0b runs after T4-1, because both edit
`typed_frontend_tests.zig` and `analyzer_mutants.zon`.

Procedure for each sub-unit T4-1 to T4-6:
1. For each STORE test, write the replacement that the record names. Each literal value cites
   its rule. When the present output disagrees with the rule, stop and report.
2. Add the T2 rows of the sub-unit, with the new tests in `killed_by`. Apply each mutant by
   hand and run `zig build test-zts`, to see the new tests fail. This run is development
   only. Revert the mutant.
3. Delete the STORE tests, the helpers that only they use, and the `len > 0` assertions that
   only they reach. `expectDirectAccepted` changes in the last sub-unit that uses it.
4. Add the corpus cases that the record names, and raise `minimum_cases` in
   `packages/tools/src/diagnostic_corpus_gate.zig` to the new count.
5. Hand back. The lead runs `zig build test-analyzer-mutants` unfiltered, then `verify.sh`.

Sub-units and their STORE tests, by start line at `a987929e`. The record gives each fixture,
writer, mutant, and replacement. R1 to R10 are the mutant rows of the record.

| Sub-unit | STORE tests | Rows |
|---|---|---|
| T4-1 signatures and annotations | 1264, 1845, 2097, 6231, 7132, 7309, 7403, 9758 | R1, R8, one row for 6231 |
| T4-2 predicates | 1873, 1987, 2028 | R2, R3 |
| T4-3 explicit calls | 3726, 4409, 4565, 4651, 6416 | R5 |
| T4-4 generic owners | 2291, 3653, 3669, 3883, 4364, 5157, 5421 | R6, one row for 3883 |
| T4-5 declarations and brands | 508, 515, 5278, 5540, 5677, 5682, 10902, 10921 | R7, R10 |
| T4-6 lowering, type-only modules, runtime | 1271, 1667, 3624, 3637, 5594, 5686, 5708, 5785, 6693, 6810, 10716 | R4, R9, rows for 3624, 3637, 5594, 5785, 10716 |

Notes from the measurements:
- 2097: the check refuses the fixture with ZTS630 and ZTS204. The replacement uses a fixture
  inside a function body.
- 2291: `identity(1, 2)` gives ZTS202 and ZTS601. The replacement types the parameter.
- 515 and 5682 assign a raw string to a nominal type. The check gives ZTS200, so these
  sources are not `good` cases.
- 6416 writes `f<any>`, which gets ZTS041.
- 5540: after T4-0, `type true` and `type function` get ZTS067, and `type null` and
  `type undefined` keep ZTS019. These are `parse/bad` cases.
- 1987: the check accepts parameters named `readonly` and `string`.
- If T4-6 passes 60 calls, the lead splits it into lowering (3624, 3637, 5594, 5686, 5708,
  5785, 6810) and modules plus runtime (1271, 1667, 6693, 10716).

T4-2 result (lead, 2026-12-02). Seven tests in `pipeline_tests.zig` replace the STORE tests
1873, 1987, and 2028. Each new test asserts one diagnostic kind, message, line, and column. One
`check/good` corpus case shows a predicate narrowing. The corpus floor is now 222, and the
bytecode identity golden has one more line. Row R2 is killed by five check tests. In
`test-analyzer-mutants`, all three tables pass, and `verify.sh` passed on an empty cache.

Row R3 keeps the whitespace tail in the narrowed span. Only three kept store tests kill R3, and
no check test kills it. No diagnostic or other output reads that tail. Decision T4-3 (a) does
not fit R3, because the runner fails an `equivalent` row that a test kills. The row therefore
names the store tests. The tail data is a candidate for deletion, and the owner decides it.

The owner chose option (a) of Decision T4-2-1 on 2026-12-02. Unit T4-7 runs after T4-6. It
deletes the `trimWhitespaceEnd` call in `predicateHeader` of
`packages/zts/src/parser/type_syntax_parser.zig`, and the function if no other caller remains.
It updates the three store tests that kill R3, and it deletes row R3, because its `old` text is
gone. If a diagnostic, a corpus golden, or the bytecode identity golden moves, the unit stops
and reports: then an output reads the tail. Gates as for T4-1.

T4-3 result (lead, 2026-12-02). Five tests in `pipeline_tests.zig` replace STORE tests 3726,
4409, 4565, and 4651, and the census fixtures that only 4409 used. Row R5 is killed by three
of them. In `test-analyzer-mutants`, all three tables pass, and `verify.sh` passed on an empty
cache. STORE test 6416 stays, because its output disagrees with a rule. The census of 4409 had
three cases with no replacement. The probes found these items:
- `id<any>(seed)` gives ZTS065, and `docs/ts-restrictions.md` gives ZTS041 for `any` in any
  position. The admission scan finds `any` in annotations but not in explicit type arguments.
  The standing rule is to fix the compiler. Unit T4-3b does it, then replaces and deletes 6416.
- A call with nine explicit type arguments to a one-parameter function reports "expected 1,
  got 8". The checker reports the projected count, which stops at 8. Unit T4-3c makes the
  message give the authored count, 9.
- `id<<string>>(1)` is accepted as `id<string>(1)`. `<string>` is not a TypeScript type, and
  row 202 refuses `<<` with ZTS001. The lead removed the test case that pinned the accept.
  The owner chose option (a) of Decision T4-3-1 on 2026-12-02: unit T4-3d refuses the
  combined opener with ZTS001 before T4-4 runs.
- `1 < "a"` gives no diagnostic. No rule covers the operand types of `<`. TypeScript refuses it
  with TS2365 (the knowledge of the lead, not measured here). The owner chose option (a) of
  Decision T4-3-2 on 2026-12-02: after FR-T4, the lead proposes a restriction for the operand
  types of `<`, `<=`, `>`, and `>=`, with a new code and a row in `docs/ts-restrictions.md`.

T4-3b result (lead, 2026-12-02). `classifyAdmissionGenericList` in
`packages/zts/src/parser/parse.zig` admitted every generic list with the policy
`.removed_only`, which does not scan for `any`. The policy is now `.general_type`. The change
covers every generic list, so `<T extends any>` now gets ZTS041 too; it got ZTS065 before. The
new call test failed first: no admission diagnostic existed. Four existing tests pinned
ZTS065 or no `any` diagnostic, and now expect ZTS041. STORE test 6416 is deleted. One
`parse/bad` case moved the R7c census to 180 and 170. All three mutant tables pass, and
`verify.sh` passed on an empty cache.

The lead found a probable second effect of the projection cap while T4-3b ran. The arity check
in `instantiateSignature` compares the projected count, which stops at 8. A call with nine
type arguments to a function with eight type parameters then probably passes with no
diagnostic. Unit T4-3c probes that case first, then compares and reports the authored count.

T4-3c result (lead, 2026-12-02). The probe confirmed the fail-open: nine type arguments to a
function with eight type parameters gave no diagnostic. Nine arguments to a function with one
type parameter reported "got 8". `CallTypeArgs` in `packages/zts/src/type_env.zig` now
carries `authored_count`, and `instantiateSignature` compares and reports it. Both new tests
failed first and now expect ZTS210 with "got 9". Mutant row `explicit-call-authored-arity`
caps the authored count at the projected count, and both tests kill it. The nominal
constructor check compares the projected count with 1. The projected count is the authored
count capped at 8, so that check refuses every count other than 1, and it is not a fail-open.

T4-3d (Sonnet, 50 calls). `id<<string>>(1)` gets ZTS001 at the `<<` operator, by the
bitwise row of `docs/ts-restrictions.md`. The shared scanner core
`scanExplicitCallTypeArgumentsCore` in `packages/zts/src/parser/type_syntax_scan.zig` admits
a list whose opener is the first byte of `<<`. The call hook `selectExplicitCall` in
`packages/zts/src/parser/parse.zig` reaches that core, so one check there decides the call
form. The legacy splitter that needed one outer angle pair removed is gone. The unit first
records the output of the call with `<<`, the same call with a space between the two `<`,
and a declaration with `<<T>>`. It fixes the call with `<<` and reports the others. Gates as
for T4-3b.

T4-3d result (lead, 2026-12-03). `scanExplicitCallTypeArgumentsCore` now refuses a list whose
opener is the first byte of `<<`. `id<<string>>("a")` gets ZTS001 at the `<<`, the bitwise
refusal. The new pipeline test failed first: the parse succeeded. Mutant row
`explicit-call-combined-opener` is killed by that test. One `parse/bad` case moved the corpus
floor to 224 and the R7c census to 181 and 171. Two depth tests used a run of bare
`<` as nested lists; they now nest `A<` to the same depth. All three mutant tables pass, and
`verify.sh` passed on an empty cache.

The probes of T4-3d and the lead found that the front end does not check the grammar of a
declaration type parameter list. These sources pass the parse and type stages of `zts check`:
`function g<<T>>(value: T): T`, `function g< <T>>(value: T): T`, `function g<1>(...)`,
`function g<"a">(...)`, `function g<(T)>(...)`, `function g<T U>(...)`,
`function g<T extends>(...)`, and `type Box<1> = ...`. `type Box<<T>> = ...` gets ZTS065, by
accident of the projection. The call `id< <string>>("a")` also passes, and the row "An
unrecognized type" of `docs/ts-restrictions.md` gives ZTS001 for an unrecognized explicit
call type argument. The probable cause is `projectedListBody` in
`packages/zts/src/parser/type_syntax_parser.zig`: it removes one outer angle pair, and the
parameter projection splits the rest on commas with no check of each name. A probe of each
form after a fix confirms or refutes this.

The owner chose option (a) of Decision T4-3d-1 on 2026-12-03: unit T4-3e runs before T4-4.
Options (b), fix only the call form, and (c), record the gap, were declined. The lead added
the forms to the row "An unrecognized type" of `docs/ts-restrictions.md`, with ZTS001 and
the replacement "a type parameter name with an optional `extends` constraint".

T4-3e (Sonnet, 80 calls). Each declaration type parameter is a name, with an optional
`in`, `out`, or `const` modifier, an optional `extends` and a constraint type, and an
optional default. The modifier and the default keep their own refusals. Any other text gets
ZTS001 at its first bad token, with the message "a type parameter is a name with an optional
`extends` constraint; write a name such as `T`". The check is a new kind of
`GenericListRefusalKind` in `eachGenericListRefusal`
(`packages/zts/src/parser/type_syntax_parser.zig`), so the three declaration sites that call
`refuseGenericListForms` in `packages/zts/src/parser/parse.zig` all get it. Comments between
the parts stay admitted. The call `f< <number>>(1)` gets the same ZTS001 as
`f<number number>(1)`, at the inner `<`. The unit measures where the call path drops the
inner angle pair before it changes code. The probe key in
`packages/tools/src/ts_restrictions_probes.zig` follows the new row text, with one probe for
each new example. Gates as for T4-3b.

T4-3e result (lead, 2026-12-03). The new kind `.not_a_name` of `GenericListRefusalKind`
checks each declaration type parameter: a name, then the end, a default, or `extends` with a
non-empty constraint. `function g<1>`, `<T U>`, `<T extends>`, `<<T>>`, and `type Box<1>`
each get one ZTS001 at the first bad token. `type Box<<T>>` gets ZTS001 and no ZTS065. Each
new pipeline test failed first. The implementer stopped on its stop conditions once, and the
lead decided five changes. D1: `selectArrowGeneric` in `packages/zts/src/parser/parse.zig`
calls `refuseGenericListForms` only after it accepts the list, so `<div />` keeps one
diagnostic. A list followed by `extends` now gets ZTS002 there in place of ZTS001; the source
is still refused. D2: the census case `malformed_tail` in
`packages/zts/src/typed_frontend_tests.zig` pinned the old accept and is deleted, and the u32
depth test has a new carrier. D3: `appendProjectedCallFragments` trims the call list in place
of removing one more angle pair, so `f< <number>>(1)` gets the ZTS001 of
`f<number number>(1)`. D4: `tokenAtOffset` in `packages/zts/src/parser/type_syntax_scan.zig`
returns the token that contains the offset, so `<<T>>` points at the inner `<`. D5: the name
readers skip leading comments, so `</* c */ T>` stays admitted. The lead added a test that a
repeated name after a comment gets ZTS018, with mutant row
`type-parameter-duplicate-after-comment`. Five mutant rows are new, and each is killed. One
`parse/bad` case moved the corpus floor to 225 and the R7c census to 182 and 172.

The lead probes after T4-3e found that an empty generic list `<>` is not refused.
`function g<>(...)`, `type B<> = number`, `const x: B<> = 1`, and the call `id<>(1)` give no
diagnostic. `const value: Box<> = ...` with a one-parameter `Box` gets ZTS200, not ZTS210. No
row of `docs/ts-restrictions.md` names an empty list.

The owner chose option (a) of Decision T4-3e-1 on 2026-12-03: unit T4-3f runs before T4-4.
Options (b), the same fix after FR-T4, and (c), record the gap, were declined.

T4-3f (Sonnet, 110 calls). An empty type parameter list and an empty type argument list get
ZTS001 at the closing `>`, by the row "An unrecognized type" of `docs/ts-restrictions.md`. A
declaration list gets the message of `.not_a_name`. A type reference such as `B<>` and a call
such as `id<>(1)` get the message of `f<number number>(1)`. A list that holds only a comment
is empty. Fourteen test sites in `packages/zts/src/typed_frontend_tests.zig`,
`packages/zts/src/pipeline_tests.zig`, and `packages/tools/src/precompile_check_tests.zig`
admit `<>`. A site whose subject is the empty list becomes a refusal test or is deleted. A
site that uses `<>` only as a carrier gets a carrier that keeps its subject. The unit first
measures the failing tests of each step, and it lists the store and type environment code
that only an empty list reaches. The lead decides that code. Gates as for T4-3b.

Result (lead, 2026-12-03). The implementer used 129 tool calls of its 110-call budget. Each
empty list gets one ZTS001 at its closing `>`. An empty arrow list `<>(x) => x` keeps one
diagnostic, the arrow ZTS001. The census cases `.empty_list`, `.empty_callable`, and
`.empty_parameters`, the precompile row `empty_alias_parameters`, the empty call and owner of
`.interleaved`, and the pipeline test that inferred the type of `id<>(1)` pinned the old
accept and are deleted. The other sites got one-argument carriers. The lead review found that
a piece with only a comment or nothing was still admitted in all three list forms:
`id</* c */>(1)`, `B<number,>`, and `function g<T, /* c */>`. `id<number,>(1)` and
`id<,number>(1)` got ZTS210.

The owner chose option (a) of Decision T4-3f-1 on 2026-12-03: T4-3f refuses every empty
piece, and the row "An empty type parameter" of `docs/ts-restrictions.md` names type
arguments too. The lead made three changes in `type_syntax_parser.zig`. The declaration walk
treats a piece with only whitespace and comments as empty. The call projection refuses an
empty piece at the `,` or `>` that ends it. The type reference parser flags a comma that a
`>` follows. Three new pipeline tests failed first with "expected error.ParseError". Six
mutant rows are new. One `parse/bad` case moved the corpus floor to 226 and the R7c census to
183 and 173. Open: the store and type environment code that only an empty list reached,
which the lead decides after FR-T4. It is the `fragments.len == 0` branch of
`populateDirectCallArguments` in `type_env.zig`, the early return of `eachGenericPiece`, and
the `body.start == body.end` check of `appendAuthoredCallArguments`, both in
`type_syntax_parser.zig`.

T4-4 result (lead, 2026-12-03). The implementer used 67 tool calls of its 80-call budget.
Eleven tests in `pipeline_tests.zig` replace the seven STORE tests of T4-4 and the fixtures
and helpers that only they used. One `parse/good` case moved the corpus floor to 227. Row R6,
`generic-owner-authored-count`, is killed by three new tests. The new row
`generic-owner-ignored-compatibility` is killed by the new ZTS601 test. Before that test, no
check test killed it. The u32 depth test has no replacement that keeps its subject, because
its 65,536-byte string literal constraint gets ZTS000 (the third item). `verify.sh` passed on
an empty cache. In `test-analyzer-mutants`, both rows are killed, and the three tables pass.
The probes found these items:
- A reference to a declared generic alias gets no type argument count check. These sources
  give no diagnostic: `function f(b: Box<number, string>): number`, `type Two =
  Box<number, string>;`, and the bare `function f(b: Box): number`. When a value flows
  through the reference, the source gets ZTS200 or ZTS203, not ZTS210. The checker emits
  ZTS210 only for calls and intrinsic types. Decision T4-4-1 is open.
- A call with the wrong count to an untyped generic function, `identity<number, string>(1)`
  after `function identity<T>(value)`, gets ZTS601 at the declaration and ZTS600 at the call,
  and no ZTS210. The source is refused. Decision T4-4-2 is open.
- A string literal type longer than 255 bytes stops the analyzer with ZTS000
  `error.TypePoolCapacityExceeded` at 1:1. A type of 255 bytes passes. The type pool stores
  the literal as a name with a u8 length (`packages/zts/src/type_pool.zig`). No row of
  `docs/ts-restrictions.md` names the limit. Decision T4-4-3 is open.

The owner chose option (a) of Decisions T4-4-1, T4-4-2, and T4-4-3 on 2026-12-03. Unit T4-4b
runs before T4-5. The call form of Decision T4-4-2 stays refused with ZTS601 and ZTS600. After
FR-T4, the lead measures string literal types longer than 255 bytes and proposes a located
refusal with a new row, or a wider length field.

T4-4b (Sonnet, 90 calls). A reference to a type that the module declares gets ZTS210 when its
type argument count differs from the type parameter count of the declaration. A bare
reference has zero arguments. The diagnostic is at the first byte of the reference name, with
the message and suggestion of the call form. The check goes into the walk of
`type_names.undeclared`, beside ZTS065, so it reaches every type position: an unused alias
body, a constraint, and an explicit call type argument too. A checker report would reach only
the annotations that a value uses. The source is refused before the type check, so no ZTS200
or ZTS203 follows. A name that a type parameter binds is skipped, and that pass gives a
function type parameter the whole file as its scope. The lead edited the row "A wrong number
of explicit type arguments" of `docs/ts-restrictions.md` with the examples `Box<number,
string>` and a bare `Box`, as Decision T4-4-1 approved. Gates: `zig build test-zts`,
`test-precompile`, `test-cli`, `test-zruntime`, `test-ts-restrictions`,
`test-diagnostic-corpus`, `test-bytecode-identity`, and `test-expert-app` with
`DEEPSEEK_API_KEY` unset. If the replay moves, stop and report (D-012).

T4-4b result (lead, 2026-12-03). The implementer used 127 tool calls: 81 of the 90-call budget,
then 46 of a 45-call extension. Seven refusal tests and one type parameter test were added to
`pipeline_tests.zig`, and the comma test now also refuses two arguments. The seven refusal tests
failed before the change. The fixtures `user_alias_too_few` and `user_alias_too_many` of
`precompile_check_tests.zig` now expect ZTS210 at 2:14 at the parse stage, as Decision T4-4-1
approved. A name that the module declares twice is checked against any declaration with the
written count. One `parse/bad` case moved the corpus floor to 228 and the R7c pins to 184 and
174. The three new mutant rows are killed. `verify.sh` passed on an empty cache, and the three
tables of `test-analyzer-mutants` pass. The restriction gate executable ran in 2 seconds on a warm
cache. The implementer reported a cold run of more than 10 minutes, which was not split into
build time and test time. These items are open for after FR-T4:
- An imported generic alias is not counted. `import type { Box } from "./box.ts";` with
  `Box<number, string>` passes the check.
- A function type parameter is in scope for the whole file in this pass. So a function type
  parameter named like an alias turns off the count check for that alias in the whole file.
- `type Box = number; type Box<T> = T;` is admitted. A probe for two non-generic declarations
  with the same name is not done. This is a probable restriction candidate.
- The count checks `firstBadAliasArg` in `type_checker.zig` and the generic application
  instantiation in `type_env.zig` are probably unreachable for a same-module alias. A probe can
  confirm it. An imported alias still reaches them.

### T4-0. Keyword type names (Sonnet, 40 calls)

Rule: a `type` declaration name or a generic parameter name that is a lexer keyword gets
ZTS067 at the name, with the message "a reserved word cannot be a name". The keyword set is
`keywords` in `packages/zts/src/parser/token.zig`. The ambient check runs first, so
`type null` and `type undefined` keep ZTS019. The refusal goes beside the ZTS019 declaration
refusal in `type_names.undeclared` and `source_frontend.refuseUndeclaredTypes`. Thus every
front end that calls them refuses the same names.

Steps: write the literal tests and the census first, and see them fail. Then add the refusal.
Amend the ZTS067 row of `docs/ts-restrictions.md`, with a probe for each new span. Add two
`parse/bad` corpus cases, a T2 row whose mutant removes the keyword refusal, and a breaking
`CHANGELOG.md` entry. Gates: `zig build test-zts`, `zig build test-ts-restrictions`,
`zig build test-diagnostic-corpus`, and `zig build test-expert-app` with `DEEPSEEK_API_KEY`
unset. If the replay moves, stop and report (D-012).

Result (lead, 2026-12-02). The new tests failed first with "expected 1, found 0". The census
has one allow case: `function f<void>(...)` gets ZTS060 from the admission scan before the
name check runs. The mutant row writes `return parser.keywords.has(name) and false;`, because
`return false;` leaves `name` unused. Three pins moved. A test in
`precompile_check_tests.zig` pinned the accept of `type true` and `type function`. The lead
moved those cases to a new ZTS067 test. The R7c census in `packages/pi/src/tools/common.zig`
counts 178 cases with a diagnostic and 168 help plans. `test-expert-app` passed offline, so the
replay did not move. `verify.sh` passed in 1,386 s on an empty cache. In
`test-analyzer-mutants`, the new row is killed. The analyzer and precompile tables pass.

Finding OT2, not caused by T4-0. The floor of `runtime_mutants.zon` fails: 2,258 tests pass
and 4 skip of 2,262, and the floor requires 2,300. On 2026-11-30 the floor passed 2,319. Units
F2, F3b, F4a to F4d, and F1d1 to F1d4 deleted tests from `test-cli`, `test-zruntime`, and
`test-expert-app`. `verify.sh` does not run this gate, so no lead gate saw the drop.
The owner chose option (a) of Decision OT2 on 2026-12-02: `minimum_tests` becomes 2,250, with a
dated comment. The lead verifies it in the lead gate run of T4-1 and commits it separately.

### T4-0b. Ambient names as type parameters (Sonnet, 30 calls)

Rule: a generic parameter name that is an ambient type name gets ZTS019 at the name, with the
message of the declaration refusal ("type name `string` is ambient and cannot be declared
again"). The ambient list is `known_types.ambient`. The check goes in the generic-parameter
loop that T4-0 added to `type_names.undeclared`, before the keyword check, so `null` and
`undefined` as parameter names get ZTS019 like `type null`. The census of T4-0 changes for
those two words. Steps: write the literal tests first (a function, an arrow, and a generic
`type` alias) and see them fail. Then add the refusal. Amend the ZTS019 row of
`docs/ts-restrictions.md` with a probe, add one `parse/bad` corpus case, add a T2 row, and add
a breaking `CHANGELOG.md` entry. Gates as for T4-0.

Correction (lead, 2026-12-02). An arrow cannot carry type parameters: the parser refuses
`<T>(x: T) => x` with ZTS001. The owners of generic parameters are functions and `type`
declarations. The dispatch replaced the arrow case with a function parameter named `Request`.

Result (lead, 2026-12-02). The three new tests failed first with "expected 1, found 0". The
census now expects ZTS019 for `null` and `undefined` as parameter names. The new corpus case
moved the R7c census to 179 cases with a diagnostic and 169 help plans. After the lead set
those pins, `test-expert-app` passed offline in the runtime floor build of the mutant gate, so
the replay did not move. In
`test-analyzer-mutants`, the new row is killed and all three tables pass. `verify.sh` passed on
an empty cache. The implementer used about 60 calls against a budget of 30.

### T3. Analyzer tests through the production analysis (Opus measure, then Sonnet per file)

T3 moves source-driven analyzer tests through the same typed analysis as production. F1 removed
the production caller of the untyped serve path. T3 changes tests and the mutants that check
them. Each file unit owns the source fixtures in its named file, including those built by a
helper. The header counts in other files give context for the census. The 13 file units define
the source migration. The two index tests in `pipeline_tests.zig` also enter the verifier unit.

Each inventory maps a fixture and each of its assertions to a replacement, existing exact
coverage, or a retained test. Record the production stages reached and the scope of each
assertion. Keep allocation sweeps, codec tests, censuses, and tests of pure helpers with their
current owners. When production refuses the source before its target pass, assert the earlier
refusal. Use an admitted case for the later verdict when the rule still applies there. Keep a
focused test of the lower-level API when admitted source cannot reach the same branch. If a
fixture exposes a defect, record it and retain its coverage until a separate unit can fix it.

#### T3a. Fixture measurement and pilot

Base `bdbbca84`, Zig 0.17.1. The unfiltered `zig build test-zts --summary all` baseline ran
3,952 tests and passed all 3,952, with an empty worktree cache. The exact text
`function handler(req)` occurs 991 times in 31 files under `packages/zts/src` and
`packages/tools/src`. It occurs 1,027 times in 41 tracked Zig files. The 13 source suites below
contain 888 of those headers. The block count includes tests with that literal in the body.
Fixtures supplied by a helper or built at run time need a separate inventory during each move.

In the detached worktree, replace `function handler(req)` before the opening brace with
`function handler(req: Request): Response`. Change no other text. Run the same unfiltered
step and group the failed test names by file. The column "Failed" counts test failures in
this experiment. It does not measure refusals that production typed analysis would report.

| File in `packages/zts/src/` | Test blocks | Blocks with the text | Headers changed | Failed |
|---|---:|---:|---:|---:|
| `flow_checker_tests.zig` | 184 | 168 | 307 | 0 |
| `flow_interp.zig` | 223 | 59 | 165 | 0 |
| `path_generator.zig` | 105 | 86 | 98 | 0 |
| `handler_verifier.zig` | 100 | 38 | 89 | 0 |
| `fault_coverage.zig` | 32 | 20 | 62 | 0 |
| `strict_checker.zig` | 113 | 46 | 49 | 1 |
| `proof_ir.zig` | 32 | 19 | 43 | 1 |
| `contract_builder.zig` | 37 | 24 | 31 | 0 |
| `effect_inference.zig` | 90 | 21 | 30 | 0 |
| `flow_evidence.zig` | 14 | 7 | 7 | 0 |
| `proof_trace.zig` | 19 | 3 | 5 | 0 |
| `property_diagnostics.zig` | 9 | 1 | 1 | 0 |
| `function_specs.zig` | 5 | 1 | 1 | 0 |
| Total | 963 | 493 | 888 | 2 |

The header run exited 1 in 494 s. The compiler root ran 2,631 tests and failed two.
The umbrella root passed 18. Zig reused the unchanged base, contracts, and engine roots.
The unfiltered summary counted 2,647 passes and 2 failures in the roots that ran.

Both failures still report ZTS071. The new header moves the nested function from column 25
to 44. The two tests are `a function declaration inside a function body is refused with
ZTS071` in `strict_checker.zig` and `a function declaration in a handler body or block is
refused with ZTS071` in `proof_ir.zig`. The header edit leaves their old column assertions.
The typed CLI probe gives ZTS071 at 1:44 for the direct declaration. For declarations in
both branches it gives ZTS071 at 1:72 and 1:125. Keep the direct and branch cases.

This experiment measures fixture text changes at the existing analysis entries.
Each file unit still measures the fixtures it moves through typed analysis.

The lead selected `function_specs.zig` for the pilot because it is a complete five-test file
with one case that needs file imports. The pilot restored the header edit before it moved
those tests to `pipeline_tests.zig`. The unfiltered run exited 0 in 435 s. It passed 2,631
compiler-root tests and 18 umbrella tests. The other three roots reused 1,303 cached passes. The five moved
tests use typed fixtures. The imported case uses the real dependency's signatures and effects.

The six admitted recursive cases fail the `total` proof. Two function-value declarations
give ZTS217 at 2:1. The imported case asserts the three declared
capsules and the single `read_only` diagnostic for `tally`. A separate CLI probe with a
narrow handler capsule gives ZTS500 at `handler.ts` 2:1 for that helper and the ZTS310
warning at `b.ts` 3:9 for the dependency's write.

The pilot ran in a detached worktree and went into the plan as evidence. At the review base
`24a776eb`, all five original tests still live in `function_specs.zig`. The first file unit
uses the pilot as a baseline for a reviewed patch.

`pipeline_tests.zig` owns the converted tests. The existing compiler-tier
`flow_checker_tests.zig` converts its cases in place and keeps their qualified test names.
`zig build test-zts` already reaches both files.
`build/packages.zig` registers `compiler_root.zig`, which imports `pipeline.zig`.
The test block in `pipeline.zig` imports `pipeline_tests.zig`. This uses the existing build
steps. The tier rules constrain import direction. A compiler-tier test can import the
pipeline, as `flow_checker_tests.zig` already does. A lower-tier analyzer does not gain a
dependency on that pipeline.

Use the existing production entry when it returns the required verdict. For a direct session,
use `DirectCheckSource.initCompileInPlace` for the production `.compile` parse. Construct
`ParsedModule` with `fromAdmittedParser` to retain the parser for intrinsic validation.
Attach the parser scopes. Set `.source_types` to `.direct` and `.strict` to `true` in
`ModuleAnalysisSession.initFull`. Select the passes for the case and complete the session.

At the report boundary, use CHECK's diagnostic projection, including
`dropRepeatsOfTypeErrors`. A boolean, type, or strict error stops the production path before
the verifier or flow pass. Assert the full diagnostic list from the stages under test. Include
the code, location, severity, and the message where the rule fixes it. Use public contract
fields, diagnostics, or structured evidence for each verdict.

Pass `session.facts()` to `prepareChecked` for verifier and flow cases. A CHECK flow fixture
uses module views, capture tables, initialization order, and the graph completeness flag.
Use real source modules and their export signatures and effects. Pass the fixture policy's
`env_public` names when the case depends on them. Keep the parse and link data alive until the
session ends. Use the production CHECK entry for graph setup that belongs to `packages/tools`.
Keep the existing imported-file fault traversal under D-006.

#### T3 file units

The budgets below limit implementer tool calls per turn. Execute one file unit at a time in
table order. The lead reviews the handback and runs the closing gates before the next unit
starts. At the budget limit, return the fixture inventory, checks, and open cases. An old
block leaves only after its assertion mapping and named mutant coverage hold.

Each proposed T2 row below names a branch and the first case it should distinguish. A T2
row changes one production branch and names the tests that must fail. Put it in the table
that runs the owning suite. `analyzer_mutants.zon` runs `test-zts`. A runtime artifact test
needs its runtime table. The candidates below have no measured kill result yet.

At the start of each unit, list the existing rows that name any test under change. Run the
old and new assertions against the same candidate in a detached worktree. Read the exact
failed test names from unfiltered runs. The replaced test must miss the strengthening
candidate and the replacement must detect it. Other existing tests may detect that same
candidate. One row can name several replacements when the comparison establishes this
result for each test. Preserve existing coverage and update `killed_by` for qualified names
that move. Keep the old assertion when a required replacement has no distinguishing
candidate within the budget. A justified equivalent row records an evidence limit.

Close each owned `OPEN:` row only when the gate reports that row as killed. The row names
the exact replacement test in `killed_by` and has `equivalent = null`. Keep the floor of
3,800 passed tests in the analyzer table. Any change to that floor requires its own decision.

Each unit ends when its inventory closes and the unfiltered `test-zts`,
`test-analyzer-mutants`, and empty-cache `bash scripts/verify.sh` pass offline. Run
`test-zts-layering` for an import change. Run `test-flow-census` for the
`flow_checker_tests.zig`, `flow_interp.zig`, and `flow_evidence.zig` units. The aggregate
gate in `verify.sh` includes D-012's offline `test-expert-app` check. Only the lead writes
each result in this plan.

| File and budget | Fixtures, exact assertions, and rule | T2 row and file end condition |
|---|---|---|
| `function_specs.zig`, 15 calls | Start with the five pilot tests. The clean capsule proves `pure`, `total`, `deterministic`, and `read_only`. The clock capsule proves `total` and gives `false` for `pure` and `deterministic`. Both diagnostic lists are empty. The exact two capsule names are `clean` and `nowMs`. Assert `total = false` for possible fallthrough and the six admitted recursive calls. Assert ZTS217 at 2:1 for both function-value declarations. Preserve their recursion coverage at the lower API if no admitted case reaches it. Assert `total = true` for the four closed helpers. In the dependency case, assert `read_only = false` for `tally` and `true` for `quiet` and `local`. Assert exactly one diagnostic for `tally` and its `read_only` declaration. Apply [proof-carrying functions](../verification.md#9-proof-carrying-functions) and the function-value restriction. | Try omitting the helper's declared proof names when resolving the typed return signature. Assert the exact declared names on all three dependency-case capsules. Map each old assertion before removing its test. |
| `handler_verifier.zig`, 50 calls | Move Result guards, optional reads, return paths, route roots, and state writes through `runVerifier`. Assert diagnostic kind, severity, source location, and route owner. For the new optional case, a read through an array element that can be absent produces exactly one `unchecked_optional_access` at the read. An explicit undefined guard removes it. Apply [checks 1 to 7](../verification.md#checks). | Own the open `handler-verifier-report-typed-absent-reads-entry` row. Choose a read that the typed receiver scan alone reports. The variant with the early return must lose that report. Keep the existing allocation probes. |
| `strict_checker.zig`, 45 calls | Move source fixtures for reassignment, iteration, operators, spreads, and callbacks. Replace the eleven absence-only assertions from T1a with the full literal diagnostic list. The accepted reassigned let, comparison, pure ternary, plain assignment, leading spread, positional arguments, and narrowed match cases should have empty strict lists under their named [profile rules](../ts-restrictions.md). Keep the no-type-data boundary test. Assert the nested declaration refusal at 1:44. | Update `strict-checker-check-entry` for any moved killer. The original pure-ternary case already rejects an impurity diagnostic. Choose a diagnostic outside its checked set to test the full-list oracle. Account for all eleven assertions. |
| `flow_checker_tests.zig`, 90 calls | Convert source and sink cases in place. Use the typed flow pass or CHECK and assert exact property verdicts and diagnostics. Under [D-015](../decisions.md#d-015-mask-declassifies-only-an-integer-literal-bound-of-4-or-less-on-an-unmodified-source-value), the original value gives `no_secret_leakage = true` at literal bound 4 and `false` at 5. Apply the published property rule in [the residual boundary](../verification.md#the-residual-boundary-in-full). Keep persistent reads unknown under D-007. | Own the open `pipeline-checked-module-flow-scopes` row. Use a typed fallback case without module views or an injected capture table. CHECK supplies a capture table and bypasses that fallback. Use a capture-sensitive verdict and measure the named mutant before closing it. |
| `flow_interp.zig`, 60 calls | Move authored cases for aliasing, callback capture, and joins through typed flow. Assert the exact property result, witness, and sink location the report exposes. A listed public env name gives an empty secret-flow list. Other literal env names retain the label. Apply [the env policy rule](../verification.md#the-residual-boundary-in-full). Keep direct transfer and allocation tests for non-source inputs. | Try omitting a captured binding in the capture-table path. Assert the exact reported property and sink. The published trace cannot establish a separate source location. Keep this row separate from the missing pipeline scope injection. |
| `path_generator.zig`, 60 calls | Move helper calls, request aliases, match callbacks, short circuits, and loops through `pathEffectFacts` and the production path generator. Assert method, status, and ordered call data. Assert polarity in `GeneratedTest.constraints` because behavior rows omit negative constraints. A callback alias retains the request constraint. Apply [Path Generator](../verification.md#path-generator). | Try dropping the adopted constraint when the callback parameter aliases the request. Require the exact constraint list to fail. Inventory the scalar, serialization, and loop-limit tests that retain independent inputs. |
| `fault_coverage.zig`, 35 calls | Move critical failures, upstream fallback, and guarded Result cases through typed path generation and the fault checker. Compare sites, severity, failure-path status, and counts. A proven upstream 2xx fallback contributes one fallback site. The same status on a critical failure gives zero fallback sites and a warning. Apply [Fault Coverage Analysis](../verification.md#fault-coverage-analysis). | Try dropping the location of an unseen failable call. Assert it through the generator's unseen-call output or CHECK's recorded cause. Preserve the distinction between a missing failure path and a fallback response. |
| `proof_ir.zig`, 35 calls | Use typed inputs for guarded, escaped, and unguarded Results. Assert the classification and each expected Result event as well as the proof verdict. A guarded read gives `deriveResults = true`. An escape and an unguarded read give `false` with different events. Preserve the folded dependency cases and the nested refusal at 1:72 and 1:125. Apply [Result Checking](../verification.md#2-result-checking) and the [executable graph](../verification.md#the-executable-graph). | Try erasing the distinction between an escaped Result and a checked Result at lowering. Require exact emitted events and verdict. Keep the runtime certificate test as existing artifact coverage. It disables the verifier, emits evidence, and asserts `results_proved = false` and `GraphResultsNotProved`. Keep codec and capacity tests. |
| `contract_builder.zig`, 35 calls | Move route, env, schema, egress, and rate-limit fixtures through `extractContract`. Assert exact serialized fields. The two POST routes give `post_only = true`. A GET on the second route gives `false`. The known rate key gives namespace `login-attempts` and `dynamic = false`. A computed key gives an empty namespace and `dynamic = true`. Apply the route and rate-limit binding contracts and [behavioral properties](../verification.md#8-author-declared-proof-discharge). | The old mixed-method case already detects dropping the non-POST arm. Preserve it. For a stronger route oracle, try dropping a route while retaining a mixed table and its property verdict. Require the exact route list to fail. Keep the pure literal serialization sweep. |
| `effect_inference.zig`, 40 calls | Move file imports, declared callbacks, and closed call paths through produced contract and helper capsule facts. Assert exact helper properties by name. A fetch helper has `has_egress = true` and `read_only = false`. A clean local helper proves `read_only`. Keep the direct incomplete-effect case when admission stops its call. Apply [proof-carrying functions](../verification.md#9-proof-carrying-functions) and [capability capsules](../verification.md#10-capability-capsules). | Try omitting the egress effect from a resolved builtin dispatch. The `has_egress` oracle detects the change. Fetch still records a write, so its `read_only` verdict alone cannot distinguish it. Retain synthetic effect algebra and bound tests. |
| `flow_evidence.zig`, 20 calls | Move branch conditions and supported or unsupported witnesses through typed flow. For the supported conjunction, assert method `POST` and path `/leak` in the solved request. Read both positive predicates and the POST exclusion in the negative variant from `Diagnostic.witness.path_constraints`. An unsupported witness produces no constructive request. Apply [the evidence limits](../verification.md#the-residual-boundary-in-full). | Try ignoring one supported method constraint during witness construction. Require the published witness method to fail. Keep synthetic evidence decoder tests with their current owner. |
| `proof_trace.zig`, 20 calls | Use the strict session for source-driven traces, then assert the serialized proof fields. The supported credential sink gives `no_credential_leakage.holds = false` and `hasAuthHeader = true`. The unsupported witness still gives `holds = false` with no counterexample. Assert the full message and witness request fields under [proof discharge](../verification.md#8-author-declared-proof-discharge). Keep the constructed branch, clock, and export cause tests with the other writer tests. | Try replacing the solved path with `/` when the trace publishes the witness. Require a typed constrained-path fixture to report its literal path. Keep each independent rendering input. |
| `property_diagnostics.zig`, 15 calls | Move the routed Result read through the typed verifier and the published violation list. Assert one `result_unsafe` row at that read, with an absent counterexample and absent stub source. Assert the route-root flag on the verifier diagnostic. The handler's guarded call supplies no witness for the routed read. Apply [Result Checking](../verification.md#2-result-checking) and the path scope under [Cost and purity](../verification.md#cost-and-purity). Keep direct JSONL encoding and allocation tests. | Try allowing the route-root case to use handler path evidence by retaining the module and function in `collectVerifierViolations`. Require the exact routed row to fail. Retain the existing positive witness case that matches `zttp:kv` and sets counterexample index 0. |

The ordered cache calls in the path generator case have argument signatures
`lit:ns|lit:one` and `lit:ns|lit:z`.

The `handler_verifier.zig` file unit also owns the two index tests in `pipeline_tests.zig`.
Use a typed diagnostic pair for the open typed-read row. Import `escapeHtml` and
`urlEncode`. Build `rows: { label: string }[]` from the request method. Read
`rows[0].label` in the first case. In the second case bind `row = rows[0]`, guard
against `undefined`, then read `row.label`. Keep the narrow `result_safe` declaration
from the CLI probe.

The CLI probe with those two imports on lines 1 and 2 gave ZTS309 at 5:48 in the unguarded
case. The narrow `result_safe` declaration also gave ZTS500 at 3:24. The guarded case
exited 0 with an empty diagnostic list. Assert the verifier-stage list exactly. It has one
`unchecked_optional_access` error at 5:48 for the unguarded source and no diagnostics for
the guarded source. The CLI adds its separate proof diagnostic. Apply
[Exhaustive Optional Handling](../verification.md#6-exhaustive-optional-handling).

The Boolean checker fallback needs its own case. Use `pipeline.resolve` without an
injected `module_facts` or type environment. Use an import whose known return shape
changes the Boolean diagnostic. Assert the exact verdict without the index, with the
injected-index variant as a control. Keep the existing fallback test until this public
assertion detects a broken fallback.

C2, the shared index change, needs a repeatable cost check. Run the admitted typed session
under `std.testing.FailingAllocator` with failures disabled. Count `allocated_bytes`
for session setup, resolution, and the verifier. Build the fixture outside that allocator.
Pin the byte count that repeated control runs measure. Check the expected diagnostics
in the same run.

Use a detached worktree for a temporary counter at `ModuleFacts.build`. Count from
`initFull` through the verifier. The full session must build one index. In separate
controls, make the Boolean checker, strict checker, or handler verifier build its own
index. Each control must build twice and fail the measured allocation assertion.
Commit a T2 row for each control in the analyzer table. These rows show that the allocation
check preserves reuse coverage. Keep the old reuse test until all three rows detect the
regression. If a count differs or a control survives, report the result before removing the old
test. Keep the temporary counter out of the commit.

#### T3 design review (2026-12-08)

Fable 5.2 reviewed the T3 excerpt. Codex Astra checked the plan against `24a776eb` and
the source. A separate Sol document review checked coherence, feasibility, and scope.
The lead checked the findings against the source and the unfiltered pilot record.

- All three reviews found a gap in the index cost check. The typed diagnostic pair and
  the cost check now have distinct acceptance criteria. A temporary count calibrates
  the allocation oracle. The committed mutants must detect a rebuild by each consumer.
- The pilot keeps the clean and clock assertions that the first design table omitted.
  The first file unit records each original assertion and the disposition of both
  pre-empted recursion fixtures. An exact admission refusal covers the language rule.
- The harness retains the admitted parser for intrinsics and applies the production
  resolution stop. The CHECK path supplies capture tables, module order, completeness,
  and policy. The missing-scope mutant stays a focused fallback case.
- Path polarity, unseen-call location, and flow witness predicates now have named
  observation points. Result proof tests assert events, classification, and verdict.
  The runtime case already checks the artifact refusal.
- The mutation steps now use the owning table, exact failed names, and the row verdict.
  The plan keeps the scope, gate, and turn-budget decisions. It leaves measured kills
  and allocation counts to the corresponding file units.

## Phase B: one definition for each fact

### S1. Remove the AOT fast path (Sonnet)

The compiler never attaches the pattern table to bytecode, so each build writes a pattern count
of 0. Only the cache reader can set it. No runtime code reads `prebuilt_response` or the
contract `aot` field.

Delete:
- In `handler_analyzer.zig`: the calls that fill the fast path (the `exact_match_map` and
  prebuilt-response block). Keep the route extraction walk and the pattern data that
  `contract_builder.zig` reads to build `contract.routes`.
- In `bytecode.zig`: the `prebuilt_response` field, `buildPrebuiltResponse`, and the pattern
  region.
- In `bytecode_cache.zig`: the pattern section and its copy in `SpanWalker.skipPatternDispatch`.
- In `object.zig`: the free of the table.
- `AotInfo` in `contract_types.zig` and its re-export in `handler_contract.zig`; the route `aot`
  flag; `countAotPatterns`; and the `has_default_response` plumbing. Owners: `pipeline.zig`,
  `contract_builder.zig`, `contract_schema.zig`, `contract_json_writer.zig`,
  `contract_json_parser.zig`, `contract_census.zig`, `contract_diff.zig`, `root.zig`, and
  `packages/tools/src/precompile.zig` and `precompile_contract.zig`.
- The `aot` key in runtime test fixtures: `build_command.zig`, `contract_runtime.zig`,
  `proofs/review.zig`, `server.zig`, and `server_test.zig`.

Raise `self_extract.FORMAT_VERSION` from 7 to 8. Copy
`packages/zts/src/fixtures/contract/full_v1.json` and `full_v2.json` unchanged to
`legacy_aot_v1.json` and `legacy_aot_v2.json` as old-contract inputs, and add a test that both
still parse. `contract_census.zig` embeds `full_v1.json` and `full_v2.json` as the expected
writer output, so they lose the `aot` entries (owner Decision 1 (a), 2026-11-30). The cache
bytes change, so `bytecode_identity_golden.txt` regenerates; the commit gives that reason.

Gates: `zig build test-zts`, `zig build test-contract-golden`,
`zig build test-bytecode-identity`, `zig build test-zruntime`, `zig build test-meta-drift`,
`zig build test-expert-app`. Budget: 80 tool calls.

### S5. One Result classifier (Sonnet)

Three hand-written classifiers decide whether a call returns a Result:
`BoolChecker.isResultCall` (a slot list filled by `scanImports`), `HandlerVerifier.resultCallee`
with `resultReference`, and `Lowerer.isResultCall` with `referenceOf` in `proof_ir.zig`. All
three use `returns == .result` from `builtin_modules.findExport`. `BoolChecker` does not know
the globals `requestJson` and `requestText`; the other two share `result_globals`.

Steps:
1. Add a census test: each export of `builtin_modules.all` with `returns == .result`, and each
   name in `result_globals`, by a literal table of binding shapes (direct import, aliased
   import, a shadowing local of the same name, a call through a local `const`). The table gives
   the expected answer of each cell. The test records each classifier's answer.
2. Add one classifier in `module_facts.zig`, and make the three callers use it. The census
   then checks the one classifier against the literal table.
3. "Changes a verdict" means that a `.diag` golden, a contract golden, or a proof-ratchet row
   moves. If that happens, stop and report.

Gates: `zig build test-zts`, `zig build test-diagnostic-corpus`, `zig build test-proof-ratchet`,
`zig build test-proof-checker`, `zig build test-contract-golden`,
`zig build test-bytecode-identity`, `zig build test-expert-app`. Budget: 60 tool calls.

### F1. `zttp serve` refuses what `zttp check` refuses (Sonnet, five units)

Rule: `zttp serve` runs the same check as `zttp check` once, before it creates the handler
pool. It refuses when the check counts any error, as `zttp dev` does
(`check.totalErrors() > 0` in `dev_command.zig`). It prints the diagnostics as `zttp check`
prints them. Every source form gets typed analysis: a file, `-e`, `.inline_code`, and
`.prepared_eval`.

Today: `validateSourceAuthority` in `runtime_cli.zig` calls `extractContract` with
`.strict = false`. `handler_instance.zig` calls `pipeline.resolve` with `.strict = false`.
`compileAndRunFileImports` in `handler_instance.zig` uses `GraphFrontendValidation`, which has
no strict checker and sets `check_types` false for prepared source. `handler_loader.zig` names
inline and prepared source `<eval>`. `source_frontend.zig` classifies `<...>` paths as
`.virtual_javascript`, and `extractPreparedEvalContract` in `pipeline.zig` sets
`source_types = .omitted`.

F1a to F1c convert fixtures first. Each converted fixture is typed and passes `zttp check`, so
the suites stay green before and after the rule. F1d then changes the rule.
- F1a: the `test-cli` fixtures (52 failures in M1) and `examples/handler/feature-probes.ts`.
  An example that `zttp check` refuses is a defect in the example, unless the refused form is
  a documented feature; then report it.
- F1b: first, make `TestHttpServer.join` in `zruntime_tests.zig` send the wake-up connection
  that `finish` sends, so that a test whose request never arrives fails (M1). Check: a probe
  handler that never fetches makes the test fail within the step, not hang. Then convert
  the `test-zruntime` fixtures and the 21 untyped sources in
  `packages/runtime/bench/compile_benchmark.zig`. Compare `zig build bench-check` with the
  baseline after the change.
- F1c: the `scripts/*.sh` heredocs, the `smoke-v1` sources, and the remaining fixtures of M1.
- F1d: the rule. Run the check in `validateSourceAuthority`. Make `-e`, inline, and prepared
  source typed. Make `type_env` a required field of `ResolveOptions`, so that the compiler
  shows each caller. Make `GraphFrontendValidation` check types for every source. Delete the
  untyped analysis mode where no production caller remains. Delete `ResolveOptions.strict` if
  `kernel_identity.zig` is its last `false` caller and its result does not depend on strict
  diagnostics; otherwise keep it and record why.

Decision F1-1 (b), owner, 2026-12-01: F1d is a design unit. Some runtime tests reach a guard
only through a form that `zttp check` refuses: F1b1 found 18 (ZTS201, ZTS203, ZTS204, ZTS214,
ZTS629). Several guard against a checker defect: the soundness incident log, the proof-explained
500 of a runtime type fault, and the non-Response incident. `precompile` already refuses such
source, so after F1d a bytecode artifact that the checker never saw is the only production
route to these guards. F1d keeps each such test. The test compiles its source with the
production parser and code generator, skips the checker, and loads the bytecode through
`loadFromCachedBytecode`. The parse mode stays `.compile`, so no test-only parse mode is added.
A pilot on one test measures the cost. The design then gets a Fable and Codex astra review and
an owner report before dispatch. The design also decides the global `fetchSync`, which no
direct test reaches after F1b1.

F1d acceptance: a table of literal cases in the runtime suite. Rows: a file; a file with one
import whose fault is in the import; `-e`; `.inline_code`. Columns: ZTS601 (untyped), ZTS613,
ZTS629. In each cell, `zttp serve` exits non-zero, stderr holds the code, and no request is
served. Add one `smoke-v1` case.

F1d docs: replace the `docs/cli.md` sentence "A handler that `zttp check` refuses can still run
under `zttp serve`." Update the `-e` examples in `docs/cli.md`, `docs/user-guide.md`,
`docs/internals/api-reference.md` (the embedding API), the serve help text in `runtime_cli.zig`,
and `scripts/release.sh`. Record D-022 in `docs/decisions.md`: serve refuses what check
refuses; it supersedes Decision 23 (a) of the 2026-11-15 ts-restrictions enforcement plan; the
runtime `JSON` object stays until a later engine pruning.

#### F1d design (lead, 2026-12-01, revision 2)

Status: revision 2 resolves the Fable and Codex astra reviews. The review record is at the end.
The owner report comes next. Where this design and the F1d paragraphs above disagree, this
design applies.

Measurements at `18df6ef1` in two private worktrees:
- MD1, the pilot. Four test shapes moved to the bytecode route: two `server_test.zig` tests
  through `HandlerPool.initWithEmbedded`, the `engine_adapter.zig` type-fault test through
  `loadFromCachedBytecode`, and the `runtime_pool.zig` lifetime-guard rows through a table
  field. The change was 5 files, 63 lines added and 17 removed. With a full-check ratchet,
  `zig build`, `test-server`, and `test-cli` exit 0.
- MD2, the acceptance sources today. Three sources fail `zttp check` with ZTS601, ZTS613, and
  ZTS629 (with ZTS600). Each one serves under `zttp serve <file>`, `zttp serve -e`, and
  `zttp-runtime serve <file>`.
- MD3, a probe of the CLI rule. The probe ran the check of `zttp check` in
  `validateSourceAuthority`, in the `zttp` build only. It refused the three sources, and the
  code was on stderr. `examples/handler/handler.ts` and both documented `-e` examples, with
  `(req: Request): Response` added, still served. `smoke-getting-started` passed. `test-cli`
  failed 3 of 770 tests: the three retired-authority tests, because the check refuses a retired
  module first. `smoke-v1` stopped at the shared-name case because of the probe's print
  prefix. `zttp check` prints that line as `a.ts: ZTS063 ...`. The script stops at its first
  failure, so its later cases did not run.
- MD4, a refusing `zttp-runtime` stub, with the MD3 probe in `zttp`, under the aggregate
  `zig build test`. The stub fired only in the 3 retired-authority tests of
  `runtime_main_tests`. No script serves a source through `zttp-runtime`. A self-contained
  output goes from `serveAppended` to `Server.init` with embedded bytecode, so it does not
  reach the stub.
- MD5. `zttp check` refuses all eight retired modules, directly and through a local dependency,
  with "unknown module". A source contract gets its retired facts only from these imports.
- MD6. `zttp check examples/handler/handler.ts` takes 0.04 to 0.07 s in a Debug build. `zttp
  check` writes its diagnostics and warnings to stderr.
- MD7, a check without the project context, in the MD4 run. The MD3 probe gave the check only
  `json_mode`. It refused `examples/modules/modules.ts` with ZTS400 and ZTS500, because it did
  not read the policy that `zttp.json` names. `zttp check` reads that policy and counts 0
  errors. In the same run, the `sql-users` intent pin of `expert_codegen_record` failed, and a
  `repl.zig` test that runs `zttp test` in a SQLite project crashed. The probable cause of both
  is the missing SQLite context. A rerun with the full options can confirm it.
- MD8, the fallout of the runtime rule. The probe made the virtual kind typed, set `.strict =
  true`, and refused a load with a strict error. It did not add the graph strict pass, so the
  cost of `check_strict` is not measured. `zig build test` and `test-zruntime` failed 38
  distinct tests: the 31 class (b) tests, the 6 class (a) tests, and one more. That test is
  "CHECK routes a TypeScript path and refuses a virtual path with ZTS052", in 6 test roots. It
  asserts that `is_typescript` is false for a virtual path, and `is_typescript` comes from
  `isTyped()`. The bench fixture `httpHandlerHeavy` failed `zttp-bench-fixtures
  --check-fixtures` with SoundModeViolation. `zts check` on that fixture counts 5 errors in
  types, sound mode, and strict. `test-examples` passed. Correction (2026-12-01, F1d1 review):
  the MD8 log shows four fixtures with SoundModeViolation, not one. The fixtures `jsonOps`,
  `gcPressure`, and `httpHandler` each fail with one ZTS106 error: a `+` operand of unknown type.
  The F1d1 probe run gives the same four fixtures.

Rule placement. The rule has two layers.
1. The CLI layer is the check of `zttp check`, with the same options and the same output.
   `zttp serve` runs it once, before replay, fixture execution, watching, and pool creation,
   for a file and for `-e`. Each `--watch` reload runs it on the new source.
2. The runtime layer is the `HandlerInstance` load. It refuses parse, type, boolean, and strict
   errors in every source form and in every module of an import graph. It does not refuse
   flow, verify, policy, required-property, or proof-profile errors. D-022 and
   `docs/internals/api-reference.md` state this list.

The check is in `zts_cli`. The `zttp-runtime` template and the embedding API do not link
`zts_cli`, so the runtime layer is their only layer. Under Decision F1d-3 (a), the template
refuses a source handler. Each refusal of the runtime layer is also a refusal of the check,
because the check runs the same checkers with the strict profile. A source that breaks this
relation fails closed: `zttp serve` refuses it at pool creation. `test-examples` and the
example census load each example through both layers. Limit: the check and `Server.init` read
a handler file separately. A change to the file between the two reads meets only the runtime
layer. D-022 records this limit.

The bypass for class (b) tests (Decision F1-1 (b)):
- `handler_instance.zig` moves the end of `loadCodeWithCachingInternal` into `emitAndRun`:
  code generation, bytecode verification, optional serialization, and the run. The check
  block and the production path do not change.
- `compileUncheckedForTest(code, out_allocator)` parses with `zq.Parser.initTyped` and
  `parseTypedIr`, the production parser in `.compile` mode. It refuses file imports, then
  calls `emitAndRun` with serialization. Outside a test build it is a `@compileError`.
- A test-only file, `packages/runtime/src/unchecked_bytecode.zig`, holds
  `uncheckedBytecodeForTest(allocator, code, expected_codes)`. It runs
  `precompile.runCheckOnlyFromSourceWithOptions` on the source as `handler.ts` in JSON mode.
  When the set of error codes is not equal to `expected_codes`, it returns
  `error.UnexpectedCheckCodes`. So each test names the reason that it needs the bypass. The
  name is a file name because F1d1 lands before the check accepts the virtual kind.
- `packages/runtime/build.zig` gives `server_tests` the `zts_cli` import. The other test roots
  have it. The import in an unreferenced test-only function does not break the `zttp-runtime`
  build (MD1).
- One test pins the ratchet: a source that `zttp check` accepts gives
  `error.UnexpectedCheckCodes`.

The open items of F1a to F1c:
- 31 class (b) tests keep their names, sources, and expected values, and each names its codes.
  Each loads its bytecode through the route that fits it: `rt.loadFromCachedBytecode` for a
  `HandlerInstance` test, `HandlerPool.initWithEmbedded` for a pool test, and the
  `.embedded_bytecode` handler source for a `Server` test. `LifetimeGuardCase` gets
  `unchecked_codes: []const []const u8 = &.{}`. Its two table consumers obey it:
  `runLifetimeGuardCaseWith`, which `example_census_test.zig` also calls, and
  `runTwiceOnOneRuntime`.
- F1d1 labels each class (b) test as one of two kinds. A guard test simulates a checker defect
  through embedded bytecode, the production route of a self-contained binary. A feature test
  exercises a ZTS629 member that no checked source reaches. Decision F1d-1 decides its future.
- 6 class (a) tests pin that a refused prepared source runs. The sixth, which Codex found, is
  `prepared evaluation keeps typed entry source through imported compilation` in
  `zruntime_tests.zig`. Each keeps the assertions that do not need the refused source to run.
  Its other assertions expect the exact refusal.

The runtime rule:
- `source_frontend.zig`: `.virtual_javascript` becomes `.virtual_typescript`, and `isTyped()`
  is true for it. Its eight users keep their behaviour. A virtual path is still refused as an
  import. `renderParseRefusal` in `runtime_cli.zig` names the kind, so it changes too.
- `handler_instance.zig`: typed analysis for every source, and `.strict = true`. A strict error
  refuses the load with `error.SoundModeViolation`, as a type error does, and prints as a type
  error prints.
- `pipeline.zig`: `GraphFrontendValidation` checks types for every source. It gets
  `check_strict`, as it got `check_booleans` for the runtime. The runtime sets it. The graph
  check runs strict in its own pass (`precompile_graph_check.zig`), so it leaves it false.
- `ResolveOptions.type_env` loses its default, so each caller names it: 3 production calls and
  16 test calls in `pipeline_tests.zig`. It stays optional, because `type_env_storage.envPtr()`
  is null for an `.omitted` dependency module of a multi-module contract.
  `ParsedModule.fromExisting` keeps its production callers in `precompile_contract.zig` and
  `precompile_imports.zig`. Only the untyped runtime use goes.
- `ResolveOptions.strict` stays. `.strict = false` is on 83 lines under `packages`. After F1d,
  80 remain, all in tests, 70 of them in `pipeline_tests.zig`. So `kernel_identity.zig` is not
  the last `false` caller, and the plan condition for the deletion fails.
- The `-e` examples become typed in this unit, because the runtime rule refuses the untyped
  ones: the release smoke in `scripts/release.sh`, `docs/cli.md`, `docs/user-guide.md`, and
  the serve help text in `runtime_cli.zig`. `verify.sh` does not run `release.sh`, so the unit
  serves that `-e` source by hand.
- Acceptance, a table of literal cases in the runtime suite. Rows: `.inline_code`, and
  `.file_path` with one import that holds the fault. Columns: ZTS601, ZTS613, ZTS629. Each cell
  gives `error.SoundModeViolation`. Each row has a control: the same source without the fault
  loads. Each fault source differs from its control by one edit. A unit test cannot read this
  stderr, so the control ties the refusal to the fault.
- `docs/internals/api-reference.md` replaces "The runtime does not type-check an inline
  source." with the list of the error classes that the runtime layer refuses.

The CLI rule:
- One function builds the check options from the analysis context: `sql_schema_path`,
  `policy_source`, and `required_properties`. `runCheckCommand` in `zts_cli.zig`, the serve
  check, and `runAnalysisFromSource` in `live_reload.zig` call it. Today the reload and the
  `zttp dev` preflight omit `required_properties`. MD7 shows the cost of a missing option.
- The serve check replaces `validateConfiguredPolicy` at its call site in `runtime_cli.zig`. It
  prints as `runCheckCommand` prints, through code that they share. On an error it prints the
  proof card and returns `error.SourceRefused`. With a policy and no error, it returns the
  checked policy, as today. A file goes to `runCheckOnlyWithOptions`, and `-e` goes to
  `runCheckOnlyFromSourceWithOptions` with the name `<eval>`.
- `zttp dev` runs `runDevPreflight` and then starts a `zttp serve` child, so it would check
  twice. Delete `runDevPreflight`, and move its tests to the serve check. `zttp test` calls
  `serveCommand` directly and has no preflight.
- `precompile_check_run.zig` accepts the typed virtual kind for source that it is given.
- `serve_policy_unavailable.zig`, the `zttp-runtime` build, follows Decision F1d-3.
- Acceptance in `smoke-v1`, a table of literal cases. Rows: a file, a file whose one import
  holds the fault, and `-e`. Columns: ZTS601, ZTS613, ZTS629. Each cell runs `zttp serve
  <source> --test <fixture>` under a time limit. It exits 1, its stderr holds the code, and it
  prints no `Pool ready` line. Each row has a control: the same source without the fault passes
  `--test`. Two more cases: a project whose `requiredProperties` names a property that its
  handler does not prove is refused by `zttp check` and by `zttp serve`, and `zttp-runtime
  serve <file>` exits 1 (Decision F1d-3 (a)). The shared-name case expects the `a.ts: ZTS063
  ...` line.
- First step: serve now prints warnings and the proof card at start. The unit counts each script
  and test that asserts the exact stderr of serve, and changes it. Stop condition: when
  `zig build test-expert-app` fails because serve output reaches a transcript, stop and report.
  A re-record needs the owner (D-012).
- At review, the lead runs two mutants by hand: "serve ignores `totalErrors`" and "the runtime
  sets `.strict = false`". The acceptance rows must kill both.

Decisions for the owner:
- F1d-1, the 13 members that ZTS629 refuses (`Error`, `Fragment`, `RangeError`,
  `ReferenceError`, `Result`, `SyntaxError`, `TypeError`, `httpRequest`, `isFinite`, `isNaN`,
  `performance`, `fetchSync`, `console.log`). After F1d, no checked source reaches them. (a),
  recommended: keep their registrations in F1d, and their feature tests use the bypass. After
  approval, the lead adds a removal unit to `docs/plan_dag.md`. That unit deletes the members
  and their feature tests, with its own measurement, because a deletion can move model-visible
  text (D-012). (b) Delete `fetchSync` and `httpRequest` in F1d, with their analyzer models.
  `git grep` finds `fetchSync` on 128 lines in 30 files under `packages`, and on 96 lines in 25
  files outside the test files. (c) Delete all 13 in F1d.
- F1d-2, the depth of the embedding-API check. (a), recommended: the runtime layer only, with
  the list of error classes in "Rule placement". (b) `Server.init` runs the check, so the
  runtime facade links `zts_cli`.
- F1d-3, `zttp-runtime serve` with a source handler. (a), recommended: refuse it, as the
  template refuses `--watch` and a configured policy today. Users never type the template name
  (`docs/cli.md`), and a self-contained output serves its embedded artifact. MD4: the cost is
  the 3 retired-authority tests, which F1d-4 changes anyway. (b) Link the analyzer into the
  template. The review removed the old option "serve with the runtime layer only", because it
  runs source that `zttp check` refuses.
- F1d-4, the retired-module message. (a), recommended: delete `validateSourceAuthority`,
  `printParseRefusal`, `renderParseRefusal`, `refuseRetiredSourceImports`, and
  `extractPreparedEvalContract` with its one test. That function has no other production
  caller. Serve then prints the "unknown module" text of `zttp check` for a retired module
  (MD5). The retired-authority tests become a census: each of the eight retired modules,
  imported directly and through a local dependency, gives `error.SourceRefused` from
  `serveCommand`. The CHANGELOG states the lost sentence. (b) Keep `validateSourceAuthority`
  before the check, so serve keeps the sentence "Source uses retired runtime authority".

Decisions F1d-1 to F1d-4 (a), owner, 2026-12-01. Units F1d1 to F1d4 run in order, and the lead
adds unit F5 below to `docs/plan_dag.md`.

Units, in order:
- F1d1 (Sonnet, 80 tool calls): the bypass, the test-only file, its ratchet test, and the 31
  class (b) tests with their codes and kind labels. Files: `handler_instance.zig`,
  `unchecked_bytecode.zig`, `packages/runtime/build.zig`, `server_test.zig`,
  `engine_adapter.zig`, `runtime_pool.zig`, `zruntime_tests.zig`. Check: `test-server`,
  `test-cli`, `test-zruntime`, and `zig build test` exit 0.
- F1d2 (Sonnet, 100 tool calls, raised from 80 at dispatch): the runtime rule with `check_strict`, the 6 class (a) tests,
  the runtime-layer table, the `-e` examples, and the embedding-API docs. It also types the
  bench fixtures `jsonOps`, `gcPressure`, `httpHandler`, and `httpHandlerHeavy`, and changes
  the `is_typescript` assertion of the ZTS052
  routing test (MD8). The check still refuses the virtual kind until F1d3. Check: the gates
  below, which run the fixture check, and the `release.sh` `-e` source served by hand.
- F1d3 (Sonnet, 110 tool calls, raised from 80 at dispatch): the options function, the serve check, the reload, the deletion
  of the `zttp dev` preflight, Decision F1d-3, the retired census, the `smoke-v1` table, and
  the stderr count. Check: the gates below and `zig build smoke-v1`.
- F1d4 (Sonnet, 50 tool calls, about 30 used): the deletions of Decision F1d-4, the `docs/cli.md` sentence,
  D-022, and the CHANGELOG entry. Check: the gates below.
- The lead updates `../ZTTP-WEBSITE` after F1d4, and runs `deno task verify` there.

Unit F5 (Decision F1d-1 (a), added by the lead on 2026-12-01). F5 deletes the 13 members that
ZTS629 refuses, their runtime registrations, and the feature tests that F1d1 labels. It
deletes an analyzer model of a member only where no other export needs it. First, F5 measures:
the files and lines of each member, and an offline `zig build test-expert-app` with one member
deleted, because a deletion can move model-visible text (D-012). The lead sets the budget from
that measurement. Stop condition: when model-visible text moves, stop and report, because a
re-record needs the owner. Gate: `bash scripts/verify.sh`.

#### F5 measurement

The inventory uses source revision `2bacdbba`. Paths in the table are relative to
`packages/zts/src/` or `packages/runtime/src/` as shown. Line numbers refer to that revision.
All 13 members have a runtime-only name in `known_globals.zig` at lines 42 to 55 and a
refusal entry in `builtin_results.zig` at lines 331 to 335.

| Member | Runtime registration and implementation | Related site |
|---|---|---|
| `Error` | `builtins/root.zig:165`, `builtins/error.zig:11` | `builtins/error.zig:112` tests the native constructor. Shared error objects still use the prototype and `toString`. |
| `Fragment` | `builtins/root.zig:294` | `builtins/error.zig:134` asserts the global value. `http.zig:554` still renders null-tag nodes. |
| `RangeError` | `builtins/root.zig:173`, `builtins/error.zig:21` | `builtins/string_builtins.zig:472` uses the native constructor. Its `repeat` test is at line 821. |
| `ReferenceError` | `builtins/root.zig:57,181`, `builtins/error.zig:31` | The first line is a Zig alias. The second registers the global. |
| `Result` | `builtins/root.zig:365–369`, `builtins/result.zig:74,80` | `builtins/helpers.zig:102` attaches the prototype to native records. `modules/data/result_mod.zig:52,89–121` uses shared Result behavior. |
| `SyntaxError` | `builtins/root.zig:56,177`, `builtins/error.zig:26` | The first line is a Zig alias. The second registers the global. |
| `TypeError` | `builtins/root.zig:169`, `builtins/error.zig:16` | `builtins/array.zig:24` and runtime `runtime_natives.zig:144` still use the native constructor. |
| `httpRequest` | Runtime `handler_instance.zig:70,464,593`, `runtime_http.zig:1364–1507` | Runtime `zruntime_tests.zig:1314,1353` labels two direct feature tests. Both `fetchSync` tests also call `httpRequest`. |
| `isFinite` | `builtins/root.zig:225–227`, `builtins/number.zig:284–292` | `Number.isFinite` keeps its runtime registration, result row, and flow row at `builtins/root.zig:190`, `builtin_results.zig:165`, and `flow_rules.zig:377`. |
| `isNaN` | `builtins/root.zig:221–223`, `builtins/number.zig:277–282` | `builtins/number.zig:403` checks both the global and the supported `Number.isNaN` method. |
| `performance` | `builtins/root.zig:301–304`, `builtins/date.zig:38–62` | `known_globals.zig:87,126` has a varying-read row and a test. `spec_discharge.zig:116` and `proof_trace.zig:162` expose `performance.now()` in user and Expert output. |
| `fetchSync` | Runtime `handler_instance.zig:64,465,613`, `runtime_http.zig:605` | Runtime `zruntime_tests.zig:4248,4332` labels two mixed feature tests. The supported `zttp:fetch` still records and consumes `http/fetchSync` trace rows at runtime `runtime_http.zig:616,1191`. `strict_checker.zig:2158` has repair text for the bare global. |
| `console.log` | `builtins/root.zig:117–120`, `builtins/console.zig:8` | `flow_interp.zig:2330` shares the log sink with `zttp:log`. `rule_registry.zig:566,574` includes the name in hashed rule descriptions. |

For the four F1d1 feature labels, run `git grep -n 'unchecked-bytecode feature:' 2bacdbba -- packages/runtime/src`.
The registration inventory supports four review groups. Allow one checkpoint for each
group. The first group covers the two number globals, `Fragment`, and the five error
constructors. The second covers `Result`. The third covers the two runtime HTTP globals.
The fourth covers `console.log` and `performance`. Preserve the imported Result ABI, the
shared native error constructors, replay rows for supported fetch, and predefined atom
numbers. See the [opcode compatibility decision](#f5-opcode-compatibility-decision) for A7.

The detached pilot removed the bare `isFinite` implementation, registration, runtime-only
name, and refusal entry. The patch changed four files, with 18 deletions and three added
lines. Offline Expert replay with `-Devidence-publish=false` matched all 13 recorded cases
on both builds. The semantics hash matched. The bare call kept its ZTS629 diagnostic and
`Number.isFinite(42)` still passed with no diagnostics. Both CLI control outputs and exits
matched byte for byte.

The pilot's `test-zts` run had one failure. The builtin census counted 119 members,
75 result rows, and 44 skips against a floor of 120 members. The baseline has 120
members, 75 result rows, and 45 skips. The removal unit must verify the exact remaining
member set and adjust the census floor to match the approved removals.

The pilot also changed admission for an imported module that exports its own
`const isFinite: number = 42`. The baseline `zts check --json` returned ZTS063 at line 1,
column 1 of the dependency. Verified compile exited 1. The pilot accepted the same
handler with no diagnostics, and verified compile exited 0. The reservation at
`modules/internal/module_graph.zig:538` uses the same list as the runtime census. The
Expert `zts_check` tool uses the same analyzer entry point as the CLI. This new probe
proves a diagnostic change outside the recorded cases.

The owner chose F5-2(a). Runtime removal keeps the existing module-name reservations.
The `console.log` and `fetchSync` flow rows still support diagnostics before strict admission
refuses the source. The supported `zttp:fetch` reader and writer keep the existing trace
row names.

#### F5 registration removal result

The runtime removed all 13 registrations. A runtime census confirms that each name is absent
from the global object and is still reserved in module graphs. All 26 CLI comparisons of
bare references and module bindings match the baseline byte for byte. The CLI still reports
ZTS629 for the bare references and ZTS063 for the conflicting bindings. The semantics hash
also matches the baseline.

The builtin result census found 107 members, 75 result rows, and 32 skips. All 3,984 analyzer
tests passed. `test-zruntime` passed 383 tests and skipped two. One skip came from the
unanswered-connect probe because the host listen queue did not fill. The supported `zttp:fetch`
tests cover the shared transport and replay behavior. Check and compile parity passed, and all
13 offline Expert cases replayed. `bash scripts/verify.sh` passed with an empty private cache
in 1,258 seconds.

#### F5 opcode compatibility decision

The owner chose A7 option 1. F5 keeps the eight legacy numeric opcode readers,
their semantics entries, and the saved-bytecode regression test. S3b already
stopped emitting the specialized opcodes in new bytecode. The runtime still reads
the saved `sub_num` fixture and returns HTTP 200 with body `"11"`.

The isolated A7 probe omitted the eight opcode dispositions from the hash input.
The public canonicalization response changed `bound.semantics_hash` from
`6f6f17bc48a511f2ca4376829f4b2b2c11560b63d75299d00e7811e31d2a09f6` to
`6146a49abc043d6536973a57c21b106585430ba72d6fc6731a84c5896443121e`.
All other fields in that response matched. All 13 recorded Expert cases still
replayed. The production hash keeps the first value. Any future retirement needs
its own stored-bytecode compatibility plan and D-012 review.

Review record (2026-12-01). Fable reviewed the reasoning, and Codex astra checked the facts.
The lead checked each load-bearing claim against the source.
- Fable 1, accepted: serve, the reload, and the `zttp dev` preflight omit options that `zttp
  check` passes. MD7 confirms the effect. Fix: the options function.
- Fable 2, accepted: the graph load had no strict pass. Fix: `check_strict`.
- Fable 3, accepted in part. The old F1d-3 (b) is removed, and D-022 lists the error classes.
  A containment census over the diagnostic corpus is rejected: a break of the relation fails
  closed, and the examples load through both layers.
- Fable 4, accepted: the smoke table reads the code, each row has a control, `--test` returns
  when the rule regresses, and a `zttp-runtime` case exists.
- Fable 5, accepted: the `-e` examples and `renderParseRefusal` move to F1d2.
- Fable 6, accepted: the ratchet takes the exact code set, in a test-only file. The name stays
  `handler.ts`, for the reason in the bypass list.
- Fable 7, accepted: kind labels, and the removal unit after approval of F1d-1 (a).
- Fable 8, accepted with a correction: only `zttp dev` has a preflight. The stop condition for
  `test-expert-app` is added.
- Fable 9, accepted: the retired census and the CHANGELOG sentence.
- Fable 10, accepted: the CHANGELOG, the website, MD8, a fourth unit, the read-twice limit, and
  the two mutants by hand.
- Codex, seven corrections: `initContractOnly` makes a type environment; 80 and 70 lines of
  `.strict = false` remain; `extractPreparedEvalContract` has one test with two calls;
  the case table has two consumers; there are six class (a)
  tests; the pilot is 5 files; and `smoke-v1` stops at its first failure.

Gates: `bash scripts/verify.sh`, `zig build test-expert-app`. Budgets from M1: F1a 80 tool
calls (61 failures). F1b has 119 failures, so it is two units of 80 tool calls: F1b1 is the
`join` fix and the first half of the failing `zruntime_tests.zig` tests in file order, and F1b2
is the rest and the benchmark sources. F1c 40 (the `smoke-v1` sources passed under M1). F1d is a
design unit (Decision F1-1 (b)), and its design sets its budget.

### S2. One driver for check and compile (design)

Facts: `compileHandler` in `precompile.zig` and `runCheckOnParsedSource` in
`precompile_check_run.zig` run the same analysis stages for single-file sources. Only compile
does single-file codegen, bytecode verification, serialization, proof evidence, route analysis,
and test generation. Only check does source refusals, policy diagnostics, canonical
diagnostics, and the proof trace. For module graphs, check already compiles: `GraphCheck.run` in
`precompile_graph_check.zig` calls `ModuleCompiler.compileAll` and keeps the result. `runBuild`
in `build_command.zig` calls compile and then check on the same source. Two of the 59 callers
of `compileHandler` are production code. Compile returns at the first failing class (boolean,
then type, then strict); check reports all three. Compile calls `collectImportedFailableCalls`
with a `null` reader; check passes a revision reader (D-006).

The design must say: the shared analysis record for the single-file and the graph paths; the
order of stderr output; how both D-006 reader paths stay; the change to the `caps` interface of
`runBuild`, which 26 tests in `build_command.zig` use; and which parity tests the merge deletes.

S2a records the current behavior before the merge. Use every tracked source case in
`tests/corpus` and every tracked TypeScript example. The record holds each input path
and the source revision. Use the existing dispositions for helper files.

Capture the exit status, stdout, and stderr for `zts check`, `zts check --json`,
and `zts compile --verify --contract` separately. Start each invocation with an
empty output directory at the same relative path. Compare the full list of
output paths. Record the exact bytes of each contract, counterexample file
such as `handler.violations.jsonl`, and generated fixture.

For bytecode, read the emitted entry and dependency arrays in execution order.
Use the encoding in `bytecode_identity_golden.zig`. SHA-256 covers the entry bytes,
then each dependency's little-endian 64-bit length and bytes. The contract's
`artifact_sha256` alone covers only the entry.

Also capture a small build and deploy fixture set through the public CLI. Use
unsigned local artifacts. Cover a clean handler, a dependency refusal, and a
handler that compile accepts and check refuses. Also cover a build verification
failure that prints its summary and no check output. Record exit status, exact
diagnostics, and the exact set of output paths under the test artifact and ledger
directories. Record the empty set for each refusal with no outputs. Use the
extracted contract and bytecode for a successful build. Include one compile run
without verification.

Commit the record as `packages/tools/src/check_compile_parity_golden.jsonl`.
The `test-check-compile-parity` build step compares the live results with that
record. The step refuses a missing, empty, or incomplete inventory. Prove the
comparison rejects a changed status, contract byte, and dependency order.
Take two matching runs before committing the record. Preserve outcomes during
the merge. The merge does not regenerate the record. If an outcome conflicts
with a standing rule, report the defect.

#### S2 design for review

**Admission and resolution.** Standalone check keeps its collecting admission.
Standalone compile keeps its compile admission. Each entry point keeps its
current path rules, source refusals, and diagnostic coordinates. A check of one
file does not emit bytecode.

For an accepted single-file build, use the compile-admitted program for shared
resolution only after a characterization proves equivalence with collecting
admission. Preserve check's source refusals. The source bytes, path, strict
setting, manifest, policy sections, and import signatures must match. The
session's verifier and flow selections and the checked preparation inputs
must match too. Build already supplies one source buffer and the same
configured policy bytes. Keep separate sessions when any condition fails.

Before enabling sharing, add the characterization to `test-check-compile-parity`.
Use the accepted single-file cases from S2a. Compare collecting admission with
the compile-admitted program and its source facts. Record the eligible cases in
the S2 result record in this plan. Reuse stays off until the characterization
passes.

**Projections.** Compile reports boolean, type, then strict findings. It stops
after the first failing class. Check reports all classes and removes repeats
under a type error only in its own projection. Keep raw diagnostics available
to compile. The existing analysis and checked observers keep their call order
and callback-local borrows. Preserve the separate locations of entry and
dependency findings.

Keep verifier, flow, and witness selection independent. Check derives its
verifier and flow options from `skip_contract`. Single-file compile selects
the verifier with `emit_verify` and selects flow. Compile folds graph proof
evidence only with `emit_proof_evidence`, which build enables. Check preserves
its own graph witness selection and fold. Prepare checked state once for
each session. Share the prepared state only if all its inputs match.

**Graphs and readers.** Keep the current separate graph compilations in build.
They differ in dependency reads, frontend refusal mode, witness selection,
table ownership, and per-module checks. The driver keeps each graph's entry
parser, ordered compile result, and diagnostics with that graph. Compile
reads the working tree. Check uses its supplied revision reader, or the
working tree by default. Keep each imported fault scan independent of graph
loading and of the other scan. Preserve its reader, call order, repeated
reads, and stopping rules under D-006.

**Ownership.** Initialize the source, analysis session, and graph at their
final addresses. The source or graph owns its parser, atoms, and string table.
An analysis session borrows those values. A graph entry session also borrows
the graph's link arena.
Release that session before the graph. Release codegen constant payloads
before destroying their compile result. Each allocation of proof evidence has
one owner. Transfer or copy owned output data before releasing analysis and
source storage. A caller can release the returned check and compile records
independently.

**Build capability.** Replace the separate compile and check capabilities
with one capability. Its outcome names the failed stage or contains the
compiled output and spec error count. Compile error, verification failure,
absent bytecode, and check error remain distinct. Migrate the capability tests
to an adapter over today's calls before sharing analysis.

Keep the refusal order. The source read can fail first. A compile error prints
the current remediation message. Verification failure prints its summary, and
empty bytecode reports `NoBytecode`. Only then does the capability run the quiet
check. Check errors propagate separately. The check prints spec failure
sections once, before build prints its refusal. The capability owns the
compiled output until it returns that output to build. On an earlier return,
it releases the output and preserves any verification summary for reporting.
After transfer, build owns cleanup. Build checks the merged contract and
required properties in that order. Keep its remaining acceptance checks
before artifacts and ledger writes.

**Retained checks.** `test-precompile` runs the CHECK reader trace and
seven-import allocation cleanup tests. It also runs the read-only database
schema tests in `precompile_sql.zig` and the schema conflict tests in
`precompile.zig`. `test-cli` runs the spec refusal, project required-property,
and `env.public` build tests in `build_command.zig`. It also runs the folded
graph acceptance and Result limit cases there. `test-proof-ratchet` checks
the proof boundary. Keep these suites under their current options.

The build capability tests must preserve the first verdict when more than
one failure applies. The public build fixtures check output order and
refusal side effects.

**Test removal.** Only the case named
`check parity: examples/handler/handler-with-imports.ts passes zts check and zts compile`
can leave the in-process suite. Its baseline must prove zero check errors in
JSON mode and successful verified compile. The observed warning gives text
status 2 and JSON status 0. Keep the other parity cases.

A two-run probe on `25f9c43a` compared 261 tracked inputs. Both runs produced
the same command streams and files for each input. Check refused 33 cases
that compile accepted. The baseline must preserve each command's result
independently. This probe does not install the baseline gate.

**Review record.** Fable and Codex Astra returned `REVISE` on the first draft.
Both identified missing boundaries for graph reuse, analysis options, diagnostic
projection, ownership, and build failures. The revision above addresses those
gaps and expands the parity criteria to cover the combined build path.

On recheck, Fable said the baseline can proceed in the Foundation sequence.
It required a named admission characterization before sharing and a public
verification-failure record. Astra requested an explicit session predicate,
compiled-output ownership on every failure, exact output sets, and named test
owners. The text above now includes those requirements. Both reviews used
source excerpts and ran no tests.

Gates: `zig build test-precompile`, `zig build test-diagnostic-corpus`,
`zig build test-contract-golden`, `zig build test-proof-ratchet`,
`zig build test-bytecode-identity`, `zig build test-cli`, `zig build test-expert-app`, and the
`zig build test-check-compile-parity` step introduced by S2a.

### S3. One specialization rule (Opus measure, then design)

Three production sites build bytecode: `precompile.zig` (single-file build),
`ModuleCompiler` in `modules/internal/compiler.zig` (module graphs), and `generateParsed` in
`parser/root.zig` (serve, dev, test, `-e`, and `zig build bench`). Only the first passes
`node_types` to codegen, which then emits eight specialized opcodes (`add_num` to `gte_num`).
Multi-file builds and the benchmarks never use them.

S3a (Opus): in a worktree, add a temporary `setNodeTypes` call on the benchmark load path. Run
each arithmetic benchmark (named in A0) ten times with and without it. Decision rule: keep the
specialization when the median of any arithmetic benchmark improves by 5% or more with it;
otherwise stop emitting it. Record the medians in this plan.

S3b (design), if the specialization goes: codegen stops emitting the eight opcodes, and the
`setNodeTypes` path goes. The opcode declarations, their interpreter handlers, and their
entries in `semantics.zig` stay, because `semanticsHash()` reaches model-visible
canonicalization output (D-012). The [F5 opcode compatibility decision](#f5-opcode-compatibility-decision)
keeps those declarations, handlers, and spec entries in the Foundation reset.

S3b, if the specialization stays: all three routes take it from
`TypeChecker.inferTypeWithoutDiagnostics`. A differential test then checks that each source of
the semantics corpus gives the same output with and without `node_types`.

Either way, regenerate `bytecode_identity_golden.txt` in scratch and compare every row.
Record the reason for any expected bytecode difference in the commit. Name each
`docs/performance.md` claim that moves. Gates: `zig build test-bytecode-identity`,
`zig build test-zruntime`, `zig build test-server`, `zig build bench-check`,
`zig build test-expert-app`.

#### S3a result

Measured from `f397972f` on an Apple M5 Max with Zig 0.17.1. Both variants used
the ReleaseFast `zig build bench` runner. The temporary load path used the same
checks in both variants and changed only the type map passed to code generation.
After one warm-up run per variant, ten pairs ran in alternating order. The runner
checked the expected result for each workload. Each median covers source loading
and execution. The one-minute host load average was 3.69 before timing and 3.63 after.

| A0 workload | Median without specialization (ms) | Median with specialization (ms) | Time saved |
|---|---:|---:|---:|
| `intArithmetic` | 1.7240 | 1.7540 | -1.74% |
| `recursion` | 8.0800 | 8.0660 | +0.17% |
| `forOfLoop` | 0.7345 | 0.7340 | +0.07% |
| `functionCalls` | 3.3310 | 3.3340 | -0.09% |

Time saved is the median decrease relative to the variant without specialization.
A separate histogram pilot counted 50,000 `sub_num` instructions in
`intArithmetic`. That was the only A0 workload that executed any of the eight
specialized instructions. The timed runner had histogram collection off.
Every workload fell short of the 5% rule. S3b takes the branch that stops emitting
the eight opcodes.

#### S3b design

Make generic arithmetic and comparison emission the single path for these eight
opcodes. In `packages/tools/src/precompile.zig`, delete the call to
`setNodeTypes` and its guard. In `packages/zts/src/parser/codegen.zig`, delete
the map field, setter, import, and numeric dispatch block. Remove the
`emitBinaryOp` node index argument, which that block owns. Keep the existing
constant, fused arithmetic, and short-circuit cases ahead of generic emission.
Both graph compile and runtime source load already use this codegen path with
the numeric map absent.

Keep the Boolean Checker map and its count for CHECK reporting until S4.
The `OK ({d} specializations)` line counts map entries. D-012 covers that text.
Correct the map comments in `packages/zts/src/node_types.zig` and
`packages/zts/src/bool_checker.zig` to describe that use. Keep the eight opcode
declarations, metadata, and interpreter handlers so the runtime can load
existing bytecode. Preserve the bytecode and artifact formats. The opcode
inventory and semantics entries also feed `semanticsHash()`, which D-012
covers. See the [F5 opcode compatibility decision](#f5-opcode-compatibility-decision).

Use this arithmetic handler as the positive control. Its loop has a typed
subtraction whose right operand is an expression.

```ts
export function handler(req: Request): Proof<Response, "deterministic"> {
    let sum = 17;
    for (const i of range(4)) {
        sum = (sum - (i % 1000) + 1000000) % 1000000;
    }
    return Response.text(String(sum));
}
```

Compile the same source with baseline and candidate
`zts compile --verify --contract handler.ts out/handler.zig`. Check that the
candidate replaces `sub_num` with `sub` in the generated bytecode. Check
equal diagnostics, generated tests, and contracts after comparing the separate
artifact SHA-256 fields. Load both serialized bytecode outputs through the
candidate `HandlerInstance.loadFromCachedBytecode`. Call `executeHandler` with
`GET /`. Require status 200 and body `"11"` for each output. The loop subtracts
0, 1, 2, and 3 from 17. Run this comparison through the unfiltered
`test-zruntime` root in a scratch worktree.

Commit the baseline bytecode array as `packages/runtime/src/legacy_sub_num_fixture.zig`
with its source revision and bytecode SHA-256. Put the regeneration procedure
in its comment. If the cache format or predefined atom IDs change,
compile the same control with the current compiler. Decode instruction
boundaries in the handler and require one generic `sub` instruction. Replace
that instruction with `sub_num`. Run the cached response test and its mutation
on the regenerated fixture. Keep the fixture, its test, and its mutation row
with the legacy reader.

In `packages/runtime/src/zruntime_tests.zig`, add
`cached legacy numeric subtraction returns eleven`. Load the fixture through
`HandlerInstance.loadFromCachedBytecode` and assert status 200 and body `"11"`.
This test covers `sub_num`. In `packages/tools/src/runtime_mutants.zon`, add one
T2 row in the legacy opcode's integer branch. It changes `@subWithOverflow`
to `@addWithOverflow` in `sub_num`. Put
`zruntime_tests.test.cached legacy numeric subtraction returns eleven` in
`killed_by`.
Use an anchor that includes the `sub_num` case label because the generic
`sub` branch has the same arithmetic line. The changed handler yields
`"23"`. Run the runtime mutation table's three build steps with this change
before adding the legacy test. Require exit 0. Then add the test and require
the mutation gate to report its failure by name. Stage the new fixture before
running the mutation gate so the snapshot contains it.

The single-call prototype at `b4393b6d` matches all 71 bytecode identity rows
and all 814 public parity command rows. Those records detect no emission change
in their current fixtures. The revised scratch control changes the byte at
zero-based offset 114 in the 282-byte serialization from `0xC6` to `0x21`.
The contract changes only its artifact hash. The unfiltered runtime suite
passes with both cached responses equal to `"11"`. With the localized mutation,
only the legacy test fails and reports `"23"`. The old runtime suite passes
with that mutation. Both CLIs return the same `spec-hash`. The offline expert
replay passes. For implementation, compare baseline and candidate
`zts spec-hash`. Compare the scratch identity capture and the ordinary parity
gate with their committed records. The measured scope expects both files to
match. If either compares unequal, identify the changed fields and their cause
before changing a golden. If the offline expert replay diverges, stop for D-012.

In `docs/performance.md`, replace the type-directed specialization claim with
the fixed bytecode patterns that remain, such as small integer comparisons and
fused arithmetic followed by modulo. Remove the Type-Directed Codegen
subsection from `docs/typescript.md`. Keep its static checks and runtime
enforcement sections. The commit records the measured reason for the emission
change and the result of both golden comparisons. Add an Unreleased changelog
entry for the artifact SHA-256 change when affected source is rebuilt.

Run the S3b gates above. Also run `zig build test-precompile`,
`zig build test-proof-ratchet`, `zig build test-check-compile-parity`,
`zig build test-zts-layering`, `zig build test-analyzer-mutants`, and
`zig build check-spine`. Run the canonical empty-cache `verify.sh` gate on
the final implementation.

##### Design reviews

Fable's first review identified a weak arithmetic oracle and the gap in golden
coverage. On recheck, it confirmed those points were addressed and required
the TypeScript documentation change and fixture regeneration procedure. The
design includes both. Fable requested another review only if the control or
mutation changes. Astra approved the emission scope and the revised legacy
test and mutation. Both reviews used source only. The scratch runs supply
the runtime and golden evidence.

### S4. Fold the boolean lattice into the type checker (design)

#### Entry points at `7f6c95bc`

Runtime single-module load and loaded-graph CHECK and compile use direct source
types. The runtime graph enables `check_types` when it enables `check_booleans`.
The graph already runs a type checker with either value of `check_types`, but
only passes it to the Boolean stage when the flag is true. The public
`pipeline.resolve` API also accepts a null `ResolveOptions.type_env`.
The public one-shot `pipeline.extractContract` uses that path for runtime
dependencies with `.omitted` source types. The graph's earlier type checker has
already gone out of scope. The sound-extraction path can run a later contract
type check after `module_scan`. Preserve the scan and refusal order, the omitted
projection, and the receipt bytes. `kernel_identity.zig` compares IR in
production. Its analysis fixture uses direct source types.

#### Implementation order

1. Establish type authority in a scratch copy. First add the
   `items.includes(1)` control below to the public resolution and graph
   fixtures. Run the graph control with `check_booleans=true` and with
   each value of `check_types`. Keep the current production Boolean
   results as the control. Pass the graph's live checker to the
   Boolean stage whenever enabled. Keep `check_types` and `check_strict` as
   separate verdict controls. When `resolve` receives a null environment,
   initialize a local `TypeEnvStorage` with `initWithSource(allocator, .omitted)`
   as `completeStandaloneTypeSession` does. Give the temporary checker
   `parsed.scopes`, `opts.type_import_facts`, and
   `opts.file_import_signatures`. If there is no canonical type import
   index, use the normal type-checker path that builds it from the IR.
   An injected `opts.module_facts` can hold a partial contract projection
   and cannot serve as the canonical fallback. Keep the optional public
   argument, the old strict and contract inputs, and an absent
   `ResolvedModule.type_checker` on the null path. Use the caller's checked
   environment for all typed paths. If a path previously had no type
   authority, keep strict unknown-operand refusals off. If a path discards
   type diagnostics, do not suppress a Boolean-stage diagnostic on the
   grounds that the type stage already reported an error. The temporary
   checker and environment end before return. Where sound extraction also needs
   later contract analysis, keep its current order until a separate change
   proves that reuse preserves it. Measure that cost on omitted dependency
   extraction with the repository benchmark before accepting a second type
   pass. Keep `MissingIntrinsicTypeEnvironment` and mandatory intrinsic
   refusals ahead of checks on partially lowered IR. Check type-checker
   health before publishing a Boolean verdict, also when strict checks
   are disabled. Exercise direct
   and omitted `resolve`, both settings of graph `check_types` with Boolean
   checks enabled, and one-shot graph extraction with an omitted dependency
   that performs arithmetic on a parameter. Compare the exact refusal class
   and the existing omitted receipt and hash tests. Include operational
   errors from checker setup and lookup, such as `UnresolvedTypeBinding`.
   If the old call succeeds and the candidate returns such an error,
   record a changed verdict.
   If a result changes, reduce the difference to a public-surface case and
   report it before removing the fallback.
2. Replace Boolean-stage inference with type-checker facts. Use the type at
   the actual operand use with its active branch narrowing. The current
   `contextTypeOf` records condition, logical, and arithmetic operands.
   Verify that each diagnostic reads the right expression, such as the
   inner operand of `typeof`. Add the missing capture
   points for the left side of `??` and the operands that decide the two
   tautology warnings. Read under the right guard, before assignment or call
   invalidation for later operands. Preserve left-to-right order. Check
   coverage in short-circuit branches, nested functions and callbacks,
   match arms, and virtual and relative imports. An unknown or refused type
   cannot prove a Boolean requirement or a tautology. Keep current unknown
   operand policy for strict and non-strict arithmetic. Preserve the
   separate facts that decide the text of arithmetic and addition
   diagnostics, the ZTS105 string-add refusal, and Result repair
   metadata. Derive those decisions from `TypePool`, expression shape, and
   the existing checker context. Do not infer from the end-of-module
   environment or create another binding map, inference lattice, or guard
   pass. Any surviving walk only selects and orders diagnostic sites. Keep
   its normal child traversal and leave the public Boolean diagnostic
   stage, grouping and de-duplication in place.
3. Compare the control and candidate before deleting the old inference.
   Capture Boolean diagnostics at the return from `resolve` and from
   the graph's Boolean stage before filtering. Also capture the public
   CLI output after filtering. Compare ordered diagnostics by stage with
   code, severity, node and source location, message, suggestion, and
   Result repair metadata. Also compare acceptance and refusal. Freeze
   the base inputs with a path manifest. The floor is all 234 tracked
   `tests/corpus` TypeScript files and all 33 tracked `examples/`
   TypeScript files. Use all 812 base probes of `test-ts-restrictions`
   from the 223 rows in `docs/ts-restrictions.md`. Include the
   null-environment and omitted-graph fixtures from `pipeline_tests.zig`.
   Record early refusals and files
   that do not reach the Boolean stage. Require the same coverage in both
   captures. Count hits per `bool_checker.DiagnosticKind` and require a
   control hit for every kind. Preserve the existing behaviour of
   ZTS100, ZTS101, ZTS102, ZTS103, ZTS104, ZTS106, and ZTS107. Cover
   annotations, literals, unions, nullable values, logical and branch
   narrowing, and absent type facts. Include assignment and call
   invalidation, a conditional with an inner operand failure, a numeric
   operand beside an optional value, and a warning with no hard error.
   Include typed member access for both warning rules. An authoritative
   type can prove more than the old warning rules report. Retain their
   current warning coverage and silence. If the candidate needs another
   inference pass to achieve that result, stop and present the difference
   for an owner decision.
   Preserve existing diagnostic and contract goldens. If a difference shows
   a defect or a change in accepted source, record the smallest
   reproducer and return to the lead. The unit cannot fix a language rule
   by making the parity test accept a new result.
4. After parity holds, remove the nine-member `ExprType` lattice, its
   node map, its `engine_root.zig` export and tier row, `unifyTypes`,
   `exprTypeOfDeclared`, and `declared_params`. Remove private flow
   state that the Boolean stage no longer needs. Keep exact test
   observations through typed public analysis. Move the direct Boolean
   test harnesses to public pipeline entry points. If two cases exercise
   the same observation, keep the case that reaches the production path.
   Replace the map assertion
   in `pipeline_tests.zig` with an assertion on the remaining public
   behaviour only if it adds coverage. Keep the
   `bool-checker-require-boolean-assignable` mutation at the authoritative
   predicate. If the independent Boolean import scan goes away, record
   the mechanism that removes its failure mode before removing
   `bool-checker-rebuilds-shared-import-index`. Keep the shared import
   test and the neighbouring StrictChecker and verifier mutations.
   If the scan remains, keep its mutation. Keep the baseline test floor
   and all unrelated rows. Regenerate the mutation check's expected
   failure names from real unfiltered runs. Apply the plan's T2
   before-and-after rule to strengthened tests. Check
   `scripts/proof-swallow.allow` against the resulting source and keep
   the guard on the rules that decide acceptance.

The design probes used the local `zts check --json` at the base revision.
One typed function exited 1 and reported ZTS103 at 2:18, ZTS107 at 3:24,
ZTS100 at 4:9, ZTS101 at 7:14, ZTS102 at 10:10, and ZTS103 at 14:24, in
that order. The last warning was inside a narrowed branch. A separate
arithmetic probe exited 1 and reported ZTS104 at 2:19 and ZTS106 at 3:20.
A warning-only probe used a `number` parameter and a `number` field of
a record parameter. Both uses had `?? 0` and `typeof ... === "number"`.
The command exited 0 and reported ZTS103 and ZTS107 for the standalone
parameter. Both member expressions were silent. These observations
establish the control output for the probes. Candidate equivalence still
needs to be measured.

The public `resolve` control used `if (items.includes(1))` with
`const items = [1, 2]` and strict checks disabled. A null type environment
gave one `condition_not_boolean` diagnostic. An environment initialized
with `.omitted` gave zero. Regular typed CHECK also exited 0 with no
diagnostics. The unfiltered `test-zts` run passed 3,986 tests in a scratch
copy of `7f6c95bc` with the added control. A change that only substitutes
the temporary checker's result would therefore expand acceptance on the
public null path. The graph's `check_types=false` path can also have this
difference. Measure it in the pilot. The first implementation step must
show how type authority can preserve the old verdict on both paths.
If it cannot do so without retaining a second inference engine, the lead
reports the case and holds the deletion for an explicit compatibility
decision.

#### Decision S4-1. Human proof card

The count is the number of entries in the old annotation map. S3b removed
the last production consumer of the annotations outside the check result. The count
now goes to the human proof card on `zts check`, `zttp check`, and source
serve preflight. CHECK JSON and the agent check protocol construct their
own outputs without this field. The expert's local check tool uses that JSON
path and gives empty stderr. Offline replay must still prove the cassettes
hold. S3b treated the line as covered by D-012. The original S4 text expected
the line to change but missed four human stderr fixtures in the CLI parity
golden.

- Option (a), recommended. Authorize removal of ` ({d} specializations)`
  from the human proof card and the matching four stderr fields in
  `check_compile_parity_golden.jsonl`. The Sound mode stage prints
  `OK` for the same inputs. Delete `CheckResult.bool_specializations` and
  its producer and update the Unreleased changelog. Keep the rest of
  D-012 in force. If an offline cassette, pin, model-visible byte, or
  evidence record moves, stop and record the change for F5.
- Option (b). Keep the count and hold the map deletion. Keep the CLI
  parity record unchanged. Revisit the deletion when the owner accepts a
  change to the proof card.

The owner chose option (a) on 2026-12-13.

The four `check` inputs are `sugar.ts`, `module_scope_mutation.ts`,
`number_assigned_to_string.ts`, and `nested_member_through_record_parameter.ts`.
Each has `OK (1 specializations)` on stderr. The baseline
`zig build test-check-compile-parity` passed at `7f6c95bc`. If the owner
chooses option (a), run the parity gate on the implementation base. Run
`zig build test-check-compile-parity -- --record <absolute-path>` twice
into new scratch files after the change. Require identical contents in the
two captures. Compare the 814 data rows with the old golden. Permit only
the four suffix deletions. Keep each exit status, stdout, remaining stderr,
and artifact field identical. The header records the source revision
separately. Confirm both CLI aliases and a source serve preflight with a
previously nonzero count. Keep the existing failure and skipped card text.
Use `examples/handler/sugar.ts` for all three. At the base revision both
check commands exited 0 with equal stdout and stderr. The serve command
with `--test examples/handler/sugar.test.jsonl` exited 0 and passed one
fixture. All three printed `OK (1 specializations)` on stderr.

#### Gates and handoff

Run `zig build test-diagnostic-corpus`, `zig build test-ts-restrictions`,
`zig build test-zts`, `zig build test-analyzer-mutants`, and
`zig build test-expert-app`. Also run `zig build test-contract-golden`,
`zig build test-check-compile-parity`, and `zig build test-proof-swallow`.
Use the full analyzer mutation table and the bounded-worker procedure in
`docs/internals/testing.md`. Run expert replay in offline compare mode.
Run the canonical gate with an empty private cache and the DeepSeek key
unset before the implementation commit. Update the architecture's analysis
pass description from the checked implementation. The lead records the
parity evidence before deleting the lattice and updating the proof card
and golden.

#### Design reviews

Fable identified three gaps. The temporary checker could enable strict
operand refusals, its configuration and new operational errors needed to
be specified, and projected CLI diagnostics could hide changes in the
Boolean stage. The design now keeps the old verdict controls, pins the
temporary checker setup, and adds raw capture with an input floor and
diagnostic census. Fable approved the revised design for a scratch pilot
and required the public resolution and graph controls recorded above.
Astra approved the revised design for the same pilot. The reviews used
source only. The probes establish base results. Deletion still requires
candidate parity.

#### Type authority pilot at `c117f60e`

The owner approved the proof-card change in S4-1(a). The scratch pilot
then compared public resolution, graph compilation, and one-shot
contract extraction. In both runs, `zig build test-zts` ran without a
filter and had a fresh local cache. The control passed 3,990 tests. The
candidate gave the existing condition check a completed TypeChecker on
paths that previously used only the Boolean lattice. The arithmetic
and strict checks kept their old inputs. The candidate passed 3,985
tests and failed these five.

| Public call and input | Control | TypeChecker candidate |
| --- | --- | --- |
| `resolve` with no type environment checks `if (items.includes(1))` | One Boolean diagnostic | Zero Boolean diagnostics |
| Graph compiler with `check_booleans=true` and `check_types=false` checks the same condition | `SoundModeViolation` | Success |
| Same graph flags check a local `flag` initialized by `items.includes(1)` | `SoundModeViolation` | Success |
| One-shot contract extraction loads an omitted-source dependency that contains the same condition | `SoundModeViolation` | Success |
| `resolve` with no type environment checks an imported `Result.ok` condition with a shared module index | Zero Boolean diagnostics | One Boolean diagnostic |

The graph control also checks `if (flag)` when `flag` comes from a
comparison. It succeeds with either value of `check_types`. The
untyped graph control distinguishes the initializers even though
both conditions read a local `flag`. The arithmetic control holds
its refusal with strict checks enabled and its acceptance with
strict checks disabled.

A second candidate consulted the Boolean lattice when the type checker
had no type. Its fresh unfiltered run passed 3,986 of 3,990 tests. The
imported `Result.ok` case passed. All four acceptance changes remained.

The authority change fails the parity check. The lead stopped before
deleting the lattice or updating the proof card.
S4-1(a) still authorizes the count and four stderr changes under its
stated gates. It gives no authority to change embedding verdicts.

#### Decision S4-2. Embedding compatibility

- Option (a), recommended. Keep the current embedding verdicts. Run the
  approved proof-card change as a separate checkpoint with its parity
  and offline replay checks. Hold lattice deletion until a design can
  preserve the existing public decisions.
- Option (b). Continue the fold with approval to change the four
  measured refusals to acceptance. Preserve the existing `Result.ok`
  acceptance and all other verdicts. Run the full differential checks,
  and report further changes for a separate decision.

The owner chose option (a) on 2026-12-13.

#### Proof-card checkpoint

Remove the specialization count, the annotation map that supplied it,
and the test of the private map. Remove the map's two allocation entries
from the proof-swallow allowlist. Preserve `ExprType`, the Boolean
diagnostic walk, the current type-authority rules, and both graph flags.
Keep the named S4 gates, the two CLI parity captures, the unfiltered
embedding controls, and the offline compare of expert replay.

Both CLI captures matched over 814 data rows. The four approved stderr
suffixes were the only changes from the baseline. The golden kept its
original header. Direct checks passed through both CLI aliases and the
source serve fixture. The unfiltered embedding suite passed 3,989 tests.
Offline expert replay matched all 13 recorded cases. Clean-cache
verification and all 66 mutations passed.

#### S4 compatibility follow-up at `b8936a55`

The public `resolve` control uses two local flags in the same function.
`items.length === 1` initializes one flag. `items.includes(1)` initializes the
other. TypeChecker records the exact `boolean` type at both condition sites.
With no type environment, `resolve` accepts the first condition and reports one
`condition_not_boolean` diagnostic on the second. With an omitted-source type
environment, `resolve` reports zero Boolean diagnostics. The five earlier
embedding controls also pass on this source revision. An operand type by itself
cannot distinguish the two legacy verdicts. The prior warning control still
reports ZTS103 and ZTS107 for the declared `number` parameter and stays silent
for the corresponding record member.

The scratch candidate removes two copies of shared logic while keeping the
existing authorities. `IrView.getTypeofComparison` reads a strict equality or
inequality between a raw `typeof` expression and a string literal, in either
operand order. Both Boolean consumers and the type checker's guard consume
the same two node indices. Each caller still interprets the operand, literal,
and branch under its own rules. The Boolean checker also uses
`module_facts.resolveAtomName` for Result properties and repair subjects. That
function keeps the two lookup orders for the atom-table and standalone cases.

The pilot changes four Zig files and removes a net 56 lines. Its corrected
unfiltered analyzer run passes the same six scratch controls as the base run.
It also passes all 234 diagnostic cases, all 812 restriction probes, the CLI
comparison over 267 tracked inputs and four projects, the layering check, and
all 13 offline Expert replays. Four focused CLI comparisons match byte for byte.
They cover the declared and member warning pair, reversed equality, reversed
inequality, and a unary operator other than `typeof`. The semantics hash matches.
This evidence supports the two shared operations and leaves the full lattice
replacement open.

#### Decision S4-3. Scope of the remaining S4 work

- Option 1, recommended. Limit the remaining work to the two shared operations
  measured above. Keep the Boolean lattice and the existing `resolve` and graph
  authority rules. Close S4 after independent design review and the existing
  production gates, including the full analyzer mutation gate and the
  empty-cache verifier.
- Option 2. Keep the full fold deferred. A later design must preserve both
  embedding verdicts for the same use-site type and the existing warning
  coverage before it can replace the lattice.

The owner chose option 1. It replaces the earlier lattice-fold scope for S4.
Two independent Sol high source reviews approved the measured patch. The first
confirmed the strict operators, raw operand checks, warning order, and narrowing
rules at each matcher call. The second confirmed both atom lookup orders, the
Result repair fields, and the existing shared-import-index mutation anchor.

#### S4-3 implementation result

The reviewed patch shares the raw `typeof` comparison matcher and the atom-name
resolver. It removes 56 net lines of Zig. The Boolean lattice and the existing
authority rules continue to determine the same embedding verdicts.

The named gates passed all 59 steps. The 234 diagnostic cases, 812 restriction
probes, contract goldens, and check/compile parity passed. The four focused CLI
controls matched their baseline outputs and exit statuses byte for byte. The
release semantics hash matched. Offline Expert replay matched all 13 cases.

The empty-cache `verify.sh` run passed in 1,085 seconds. The full mutation gate
passed in 3,445 seconds. Its tables caught all 59 analyzer, three precompile, and
four runtime mutants. The two Boolean-checker mutants produced the same named
failures as the previous full run. This completes S4 within the approved scope.

### S7. One copy of each lexical rule (Sonnet)

The type parser and scanner keep their own `isIdentifierStart`, `isIdentifierContinue`,
whitespace and trivia skippers, and 13 quote-scanning functions in `type_syntax_scan.zig` (the
count includes wrappers). Move each shared rule to `packages/zts/src/parser/lexical.zig`, used
by the tokenizer, the type parser, and the scanner, with its row in `scripts/zts-tiers.allow` and
the re-exports in `type_syntax.zig`. The full move of the type parser onto the token stream is
not in this plan, because type positions decide the columns of admission codes ZTS041 to ZTS069.
Gates: `zig build test-zts`, `zig build test-diagnostic-corpus`,
`zig build test-ts-restrictions`, and the frontend fuzz test. Budget: 60 tool calls.

#### S7 result

`parser/lexical.zig` supplies the shared rules for ASCII identifiers, type
whitespace, comments, and quoted text. The callers keep their source bounds,
diagnostic offsets, and recovery rules. The tokenizer keeps its logical
erasure scan for strings and uses the shared scan for template text.

The unfiltered analyzer suite passed, including the frontend fuzz tests.
All 234 diagnostic cases, 812 restriction probes, and 814 CLI comparison
rows matched their expected results. The layer check passed. Offline expert
replay matched all 13 cases. The empty-cache `verify.sh` run exited 0 in
1,415 seconds.

The full mutation gate caught all 66 variants and exited 0 in 4,126 seconds.
All baseline counts, row verdicts, and observed test names matched the parent
run. `type-only-module-block-comment-end` now injects the same fault at the
call site. It still trips the contract extraction test for a type-only import
and the type-only module matrix.

## Phase C: approved feature removals

### F4. CLI features (Sonnet, four units)

Each unit updates the docs that name its feature, adds a `CHANGELOG.md` entry, and runs
`zig build test-cli`, `zig build test-cli-abuse`, `zig build test-expert-app`,
`zig build test-docs-drift`, then `bash scripts/verify.sh`. Budget: 40 tool calls each.

F4a, `prove-behavior`: delete `packages/tools/src/prove_behavior.zig` (256 lines), its row in
the `zts_cli.zig` command registry (this removes both the `zts` and the `zttp` form), and its
abuse case in `cli_abuse_check.zig`. `contract_diff.zig` and `behavior_canonical.zig` stay,
because live reload, the PR gate, the expert, and canonicalize use them. The 57 tests named
`prove-behavior:` test `contract_diff` and stay unchanged. Docs: `docs/cli.md`,
`docs/proofs-and-receipts.md`, `docs/verification.md`. Run `zig build test-module-boundary`, and
remove an allowlist row only if the gate reports it unused.

F4b, `edit-simulate`: delete the command part of `edit_simulate.zig` (`runWithArgs`,
`runWithArgsWriter`, `readStdinJson`, `printHelp`, `writeProjectContextFailure`, and their two
tests) and its registry row. Keep `simulate`, `writeResultJson`, `discoverProjectPaths`,
`readAllStdin`, and `max_stdin_json_bytes`. Edit the `cli_help.zig` test that requires the text
"zttp edit-simulate". Do not change the tool descriptions in `pi_goal_candidate.zig` and
`zts_expert_canonicalize.zig` (D-012). Docs: `docs/cli.md`.

F4c, autoloop: delete `packages/pi/src/autoloop.zig`; the `--handler`, `--goal`, and
`--max-iters` flags and `runAutoloop` in `app.zig`; the flag tests in
`packages/runtime/src/cli_args.zig`; the help lines in `cli_help.zig`; the golden in
`build/goldens.zig` that expects "autoloop verdict: achieved"; and the root entry in
`tests.zig`. Keep `property_goals.zig`, because `pi_goal_check` and `pi_repair_plan` import it.
Keep the reader of the `autoloop_outcome` session event for old journals (D-017), and delete
its writer. Check each import of `autoloop.zig` for a module that becomes unused. Keep
`examples/autoloop/handler.ts` and change its README text. Docs: `docs/cli.md`,
`docs/user-guide.md`, `docs/internals/zts-expert-contract.md`, `docs/roadmap.md`,
`STRATEGY.md`, `examples/README.md`, `packages/pi/README.md`. Website: change the `--goal`
claim in `../ZTTP-WEBSITE/static/index.html` and the date in `static/sitemap.xml`, run
`deno task verify` there, and commit on the website's local main.

F4d, `proofs badge` and `proofs export`: delete the two commands and `renderMarkdown`,
`renderHtml`, and `renderSvg` in `proofs_cli.zig`, with their tests, when no kept command uses
them. Edit the public `proofs` argument list in `dev_cli.zig` and the `proof_surface` rule in
`tooling/release_check.zig`, which requires the text "badge". `watch`, the ledger follower, and
the TUI card stay (R1 and R2).

### F2. Scripted model client (Sonnet)

`packages/pi/src/standin/` has 9 files and 5,818 lines, plus `standin_tests.zig` (16 tests)
and `standin_range_tests.zig` (20 tests). The expert loop calls `loop.ModelClient`. `loop.zig`
already has the test clients `CannedClient` and `SequenceClient`.

Steps:
1. For each seed class, a scripted client returns the same turns as the playbook arm. Every
   literal assertion of the seed tests stays unchanged (`veto_retry_count`, `roundtrips == 4`,
   `compiler_authored_apply`, the final file bytes).
2. Add one assertion for each arm: the request that the client receives on the retry call
   holds the seed's diagnostic code. Today the stand-in refuses when the ask names a seeded
   diagnostic but the file is not that seed's source; this assertion keeps that check.
3. Port the two-fill hole test (the second published frame shows the first edit).
4. Keep the unseeded-rules census and its `[seed-coverage]` output in
   `standin_range_tests.zig`, unchanged in both directions, because
   `scripts/check-residual-guards.sh` and `scripts/check-convergence-emitter.sh` name that file.
   Keep the step name `test-standin` and the `"stand-in"` test filter in `build/host_tests.zig`;
   each new test name holds "stand-in". Add an explicit case floor to the seed test.
5. Keep one loopback socket test of the local client's success path in
   `providers/local/client.zig`, because the stand-in is today the only such test.
6. Delete `server.zig`, `request.zig`, `playbook.zig`, `range.zig`, `prompt_grammar.zig`,
   `source_grammar.zig`, `main.zig`, `standin_main.zig`, the range tests other than the census,
   `packages/pi/docs/standin-range.md`, and the `zttp-standin` step (`build/tooling.zig`,
   `build.zig`). Keep `defect_seeds.zig` and `hole_seeds.zig` unchanged.
7. Leave every evidence script and `docs/coverage.md` to F3. Update the stand-in section of
   `packages/pi/AGENTS.md`.

Gates: `zig build test-standin`, `zig build test-expert-app`, `zig build test-residual-guards-drift`,
`zig build test-convergence-emitter`, then `bash scripts/verify.sh`. Budget: 90 tool calls.

### F3. One evidence record (design)

Facts: the stack is `tooling/evidence_publish.zig` (1,023 lines), `evidence_marker.zig` (618),
`coverage_union.zig` (829), `release_provenance.zig` (445), part of `release_check.zig`
(1,074), and the scripts `update-coverage.sh`, `update-convergence.sh`,
`check-convergence-emitter.sh`, and `test-evidence-marker.sh`. It writes
`docs/convergence.json`, `docs/convergence.md`, `docs/coverage.json`, and `docs/coverage.md`.
The replay compares three fields of `docs/coverage.json` (`corpusVersion`, `rulesTotal`,
`rulesTripped`) with what it computes, and no field of `docs/convergence.json`.
`release_provenance.zig` checks the publication flags, a clean source, a source commit that
precedes `HEAD`, and no later change outside the evidence paths.

Decisions that this plan makes now:
- The record holds the numbers of the current run. Its history is the git history of the
  record file. The dated rows of `docs/convergence.md` stay readable at their commits and tags.
- The provenance checks stay, in the gate that checks the record.
- The website links to the v0.27.0 tag pages and stays true.

The design names: the record path and its fields; for each field, the replay check that fails
on a changed value, or an allowlist row with a reason; the files and steps that go; the edits to
the Binds lines of D-012 and D-009; and the budget. Files to account for: `build/host_tests.zig`,
`build/repo_gates.zig`, `build/tooling.zig`, `build.zig`, `tooling/verification_routes.zig`,
`agents.json`, `scripts/manual-scripts.allow`, `.gitignore`, `RELEASE_CHECKLIST.md`, and the
residual-guard dependency on the stand-in log.

#### F3 design (2026-12-01, revision 2 after the Fable and Codex astra reviews)

Measurements at `db3c06d4`, from two runs of `zig build test-expert-app -Devidence-publish=true`
with an empty cache:
- Both runs exit 0, in 95 s and 44 s.
- Every metric and every identity hash is the same in both runs. Each one also equals the value
  in the published `docs/convergence.json` and `docs/coverage.json`.
- Only `runId` and `resultRunHash` differ. `runId` holds the clock and the process id.
- `zig build release-provenance` exits 1. The 46 commits after `c4a67234` change 204 files,
  among them `AGENTS.md`, `CHANGELOG.md`, and a skill file. No published number moved.
- `zig build release-check` exits 1, only on its `release_provenance` check.

The replay already pins most numbers case by case, on the headline provider and model. Each
case's first-draft quality must match its flow artifact (`error.CassetteRatchetMismatch`). Its
first-attempt green must match `expect_first_attempt_green`. Its intent outcome must match
`expect_committed_intent_pass` (`error.RuntimeIntentPinMismatch`). `validateCoverageObservation`
requires the tripped set to contain the committed `coverageBaseline` rules.

Record. The replay writes one file, `docs/evidence.json`. The renderer is `std.json.Stringify`
with `.whitespace = .indent_2` over one struct, and the file ends with one newline. The field
order is the struct order:

| Field | Value at `db3c06d4` | Independent check besides the record compare |
|---|---|---|
| `corpusVersion` | `70fdb6e5…` | `coverageBaseline` pins this identity (`MissingProviderCoverageBaseline`) |
| `provider` | `deepseek` | the new headline refusal (below) |
| `model` | `deepseek-v4-flash` | the new headline refusal (below) |
| `cases` | 13 | `expectEqual(record_corpus.len, passes)` |
| `rawFirstDraftPasses` | 6 | the per-case draft ratchet |
| `firstAttemptGreens` | 6 | the per-case `expect_first_attempt_green` pin |
| `finalGreens` | 11 | none |
| `medianRoundtrips` | 4 | `expertMeasurementGate` refuses 0 (new in compare mode, below) |
| `intentPasses` | 11 | the per-case `expect_committed_intent_pass` pin; it needs the installed `zttp`, which `needs_install` builds |
| `intentChecked` | 13 | `expertMeasurementGate` needs 13 (new in compare mode, below) |
| `rulesTotal` | 56 | `error.RuleRegistryTooSmall` below 56 |
| `tripped` | `ZTS400`, `ZTS500`, `ZTS502` | the `coverageBaseline` minimum set |
| `untripped` | 53 codes | none; the registry minus `tripped` |
| `offRegistry` | 5 codes | none |

The check for every field is the same. When publication mode is off, the replay renders the
record and compares its bytes with the committed file. A missing or unreadable file fails with
`error.EvidenceRecordUnreadable`. Different bytes fail with `error.EvidenceRecordStale`. Both
errors print the committed line, the rendered line, and the write command. So a changed value
in any field fails the replay, and no field needs an allowlist row. This compare takes the
place of `assertCoveragePageCurrent`.

Two rules close the paths that skip the compare today:
- Headline refusal. When `ZTTP_CODEGEN_REPLAY_PROVIDER` is not set, the replay fails with
  `error.OffHeadlineCorpus` if a cassette model differs from `headline_model`. Today a corpus
  that is off the headline as a whole skips every headline pin without a failure.
- Measurement gate. On the headline, `expertMeasurementGate` fails the replay in both modes.
  Today it runs only in publication mode, and its failure only clears `publishable`.

The render test. One function takes the `CodegenSummary`, the provider, the model, the corpus
identity, and the three code sets, and returns the record bytes. A test calls it with literal
inputs in which each numeric field has a different value, and compares the result with a
literal expected text. So a swapped field mapping fails the test, although the corpus today has
equal pairs (6 and 6, 11 and 11, 13 and 13). The lead also swaps two fields by hand in review
and confirms that the test fails.

Write. `zig build test-expert-app -Devidence-publish=true` keeps its option. The option reaches
the test as a compiled build option, and the `ZTTP_EVIDENCE_PUBLISH` environment variable goes.
So an exported shell variable cannot turn off the compare. In write mode the replay skips the
compare and writes `docs/evidence.json` through the absolute repository root, as the last
statement of the headline test. It refuses to write off the headline, when the replay is
filtered (`replayIsFiltered`), or when a case did not replay. Only the lead runs write mode.
A unit record lists each diff of `docs/evidence.json`, as D-012 requires for evidence files.

Cache. `build/host_tests.zig` adds `docs/evidence.json` as a file input of the
`test-expert-app` run (`Step.Run.addFileInput` exists in Zig 0.17.1). So a change to the record
alone reruns a cached replay. The run does not key on the cassettes, which the replay reads at
run time. That gap is older than F3. `scripts/release.sh` removes `$work/cache` with the other
work directories, so each release run replays from an empty cache.

Dropped fields, with the reason for each:
- `runId`, `resultRunHash`: they change on every run, so a compared file cannot hold them.
- `sourceCommit`, `sourceDirty`, `recorded`, `commit`: the git history of the record names the
  commit, and the compare at that commit replaces them. Decision F3-1 covers this.
- The percent fields: each one is a ratio of two fields that stay.
- `rulesTripped`: the length of `tripped`.
- `emptyResponses`, `timeoutFailures`, `decodeFailures`: the replay writes a constant 0.
- `complete`, `publishable`, `publicationMode`, `expectedCases`, `completedCases`,
  `corpusCases`: the replay writes only a complete, unfiltered run, and `cases` remains.
- `modelRevision`, `providerRuntime`, `requestPolicy`, `providerToolCount`,
  `providerToolBytes`, and the 14 condition hashes (`headlineInputHash` through `policyHash`,
  without `resultRunHash`): they identify the conditions of the run. The record's commit
  identifies the same conditions, and the replay at that commit reproduces the numbers. This
  removes a check: the record no longer shows when a condition changed and no number moved. A
  reader finds the conditions from the commit. A change to model-visible text still fails the
  cassette replay (D-012). `modelRevision` is `null` today.
- `seedSuite`: `zig build test-standin` asserts the seed census. After F3b nothing reads
  `[seed-coverage]`, so F3b deletes the print and keeps the census assertions.
- `corpusUnion`: `coverage_union.zig` unions the tripped sets of every recording of one corpus
  identity. It equals `tripped` today (3 recordings, 1 distinct set), but a re-record under the
  same identity can make it larger. The record holds the current run only, as this plan
  decided, so the union across recordings is no longer published.

Decision F3-1 (owner). The plan text above says "The provenance checks stay, in the gate that
checks the record." Option (a) departs from that text.
(a) The record compare at the checked commit takes the place of the eight checks of
`release_provenance.zig`. Recommended. `scripts/release.sh` requires a clean tree and unsets
`DEEPSEEK_*` and `ZTTP_CODEGEN_*`. With the cache removal above, it replays from an empty cache.
It runs `bash scripts/verify.sh --release`, which runs the replay and its compare at the
release commit. The later `--publish` call reuses the verified manifest and runs no gate. The
table maps each old check to its replacement.
(b) Keep the provenance checks. The record also holds `sourceCommit` and `sourceDirty`, outside
the compare, and an allowlist names these two fields with that reason.
`release_provenance.zig`, `release-provenance`, its route, and the `release_check.zig` check
stay, with `docs/evidence.json` as the one evidence path. Each release then needs a publish
commit after its last source change, as today.

| Old provenance check | Replacement under (a) |
|---|---|
| 1. The file is readable and parses | the compare reads the file: `EvidenceRecordUnreadable` |
| 2. The top level is an object | the byte compare |
| 3. `complete`, `publishable`, `publicationMode` are true | the write refuses a filtered, partial, or off-headline run; the compare runs over all 13 cases; the compiled option keeps write mode out of a release |
| 4. `sourceDirty` is false | `release.sh` refuses a dirty tree before `verify.sh --release` |
| 5-7. `sourceCommit` is hex, exists, and is `HEAD` or an ancestor | the compare runs at the commit itself |
| 8. No later change outside the evidence paths | a later change that moves a number fails the compare; a change that moves none passes |

Under (a), check 8 becomes narrower in one way: a commit that changes the compiler but no
number passes. Today that commit fails `release-provenance` until a republish commit lands. The
numbers in such a republish commit do not change, as the 204 files above show.

Owner resolution (2026-12-01): option (a) of Decision F3-1. Decision F3-2 (a): the lead
dispatches F3a, and then F3b after the F3a commit, with no stop between them.

Units. F3 runs as two Sonnet units, because F4 and F2 each ran past budget. Each unit edits
without committing. The lead reviews the diff, reruns the gates with an empty cache, and
commits.

F3a, add the record (Sonnet, budget 70 tool calls). Files:
- `packages/pi/src/expert_codegen_record.zig`: the render function and its literal test, the
  compare, the write, the headline refusal, and the measurement gate in both modes.
- `build/host_tests.zig`: the compiled `evidence-publish` option in place of the environment
  variable, and the file input.
- `scripts/release.sh`: add `"$work/cache"` to the `command rm -rf` line of the work
  directories.
- `docs/evidence.json`: written by the replay in write mode, never by hand.
- `docs/decisions.md`: the D-012 Binds line.
- `docs/internals/cassette-recording.md`: the record, its write command, the lead-only write
  rule, and one statement: the record at a commit is the replay of that commit, and a release
  tag is the published claim.
- `docs/internals/testing.md`: the `ZTTP_EVIDENCE_PUBLISH` row becomes the build option.

The old pages and markers stay until F3b. The two publish scripts already pass only
`-Devidence-publish=true`, so they need no edit. Gates:
`zig build test-expert-app -Devidence-publish=true`, then `zig build test-expert-app`,
`zig build test-release-workflow`, `zig build check-spine`, and `bash scripts/verify.sh`. The
lead probes, each followed by a restore:
- Change `finalGreens` to 10 and require `EvidenceRecordStale`.
- Export `ZTTP_EVIDENCE_PUBLISH=1` and require that the compare still runs.
- Swap two field mappings and require that the render test fails.
- Run `zig build test-expert-app` once in the arm64 Linux container with the container command
  of `scripts/release.sh`, and require the same record bytes. Wait not measured.

F3b, remove the old stack (Sonnet, budget 90 tool calls). Under (a):
- Delete `tooling/evidence_publish.zig`, `tooling/evidence_marker.zig`,
  `tooling/coverage_union.zig`, and `tooling/release_provenance.zig` (2,915 lines).
- Delete `scripts/update-coverage.sh`, `scripts/update-convergence.sh`,
  `scripts/check-convergence-emitter.sh`, and `scripts/test-evidence-marker.sh` (616 lines).
- Delete `docs/convergence.json`, `docs/convergence.md`, `docs/coverage.json`, and
  `docs/coverage.md`. They stay readable at `v0.27.0` and at the earlier tags that contain them.
- `packages/pi/src/expert_codegen_record.zig`: delete `assertCoveragePageCurrent`, the
  `[codegen-convergence]` and `[proof-coverage]` prints, `markerJson`, and each function or
  type that loses its last caller, with its tests. Keep `headlineInputIdentity`,
  `coverageBaseline`, `validateCoverageObservation`, `expertMeasurementGate`,
  `replayIsFiltered`, and the write-mode reader. Keep `expert_evidence_identity.zig`, because
  `expert_security_probes.zig` imports it. Delete its types and functions that lose their last
  caller, such as the result-run, manifest, and source-revision identities, with their tests.
- `build/tooling.zig`: delete the four modules, their executables and tests, the steps
  `evidence-publish`, `test-evidence-publish`, `release-provenance`, `test-release-provenance`,
  `coverage-union`, and `test-coverage-union`, the `evidence_stream_probe` of
  `test-native-gates`, the `release_provenance` import into `release_check`, and the returned
  fields.
- `build/repo_gates.zig`: delete `test-convergence-emitter` and `test-evidence-marker`, their
  fields, and the "release evidence" words of the file comment.
- `build.zig`: delete the five `test_step` dependencies on those runs.
- `build/host_tests.zig`: change the comments of the `evidence-publish` option and of the
  coverage census to name the record. The residual-guard dependency
  (`residual_guards_drift_step` on the `test-standin` run) is build-graph order only.
  `scripts/check-residual-guards.sh` reads source and catalogs, not the log, so the dependency
  stays.
- `tooling/release_check.zig`: delete `addReleaseProvenanceCheck`, its parameter, its import,
  its test, and `test-evidence-marker` from `build_gate_markers` and from the test fixtures.
  Keep `release_only_verify_marker`, and change its comment to name the release-only routes.
- `tooling/verification_routes.zig`: delete the route "release evidence provenance".
- `build/step_coverage.zig`: no edit. It classifies steps through the routes; its gate must pass.
- `agents.json`: delete the rows of the eight removed steps, and edit the `test-native-gates`
  row if it names the probe.
- `scripts/manual-scripts.allow`: delete the two `update-*.sh` rows.
- `.gitignore`: delete the `__pycache__/` and `*.pyc` rows and their comment. Their reason was
  the dirty-tree refusal of the publishers. `release.sh` also refuses untracked files, and the
  repository has no Python, so no such file appears.
- `RELEASE_CHECKLIST.md`: delete the `release-provenance` item.
- `packages/pi/src/standin_range_tests.zig`: delete the `[seed-coverage]` print and the code
  that only feeds it, keep the census assertions, and change the comment that names
  `update-coverage.sh` and `extract-evidence-marker.py`.
- `scripts/check-docs-drift.sh`: delete `convergence` from the exclusion pattern of
  `syntax_hits`.
- Docs: `AGENTS.md` (one table row for `docs/evidence.json` in place of two), `README.md`,
  `STRATEGY.md`, `docs/README.md`, `docs/internals/cassette-recording.md` (the publish section),
  `docs/internals/testing.md`, `docs/provable-reach.md`, and `docs/roadmap.md`.
- Relative links to the removed pages become links to the `v0.27.0` tag pages in six solution
  files: `deterministic-stand-ins-exercise-model-paths-offline.md`,
  `a-label-union-that-never-narrows-refuses-a-clean-program.md`,
  `a-proxy-signal-carried-a-proof-it-never-claimed.md`,
  `two-hole-fills-in-one-turn-do-not-compose.md`,
  `empty-label-set-claimed-a-value-was-clean.md`, and
  `validate-json-strips-the-label-it-was-asked-to-check.md`, and in the three links of
  `CHANGELOG.md`. Dated plans under `docs/plans/` and `advisor-plans/` stay unchanged as history.
- `check-spine` checks each symbol anchor (a Zig path, `#`, and a declaration name) in every
  tracked Markdown file. Two solution files anchor symbols that F3 deletes:
  `a-guard-that-every-input-satisfied-refused-the-first-new-one.md` (`assertCoveragePageCurrent`,
  `evidencePublicationMode`, and `compute` and `Failure` of `coverage_union.zig`) and
  `a-stale-cassette-is-loud-and-an-unsatisfiable-seed-is-silent.md` (`intentSuiteIdentity`).
  Each such anchor becomes a `v0.27.0` tag URL, and the body stays as history. No dated plan
  anchors a deleted symbol (measured with `git grep` on 2026-12-01). This plan also names no
  anchor, so F3b leaves it valid.
- `CHANGELOG.md` `[Unreleased]`: the record, the removed pages, scripts, and build steps, and
  the tag where the old pages stay readable.
- `docs/plan_dag.md`: the lead edits the F3 row.

Under (b), F3b keeps `release_provenance.zig`, its two steps, its route, its
`release_check.zig` check, and the `RELEASE_CHECKLIST.md` item, and sets its evidence paths to
`docs/evidence.json`.

Binds. D-012: replace `docs/convergence.json` with `docs/evidence.json` (F3a). D-009: no edit,
because it binds `scripts/release.sh`, `tooling/repo_gate.zig`, `tooling/release_check.zig`,
and `build/step_coverage.zig`, and all four stay.

Website: no edit. `static/index.html` links to the v0.27.0 pages, which stay true.

Correction (2026-12-01, lead): the tag in the F3b list is wrong. The last release tag is
`v0.27.2`. Its copies of the four old pages are byte-equal to the copies that F3b deletes, and
the `v0.27.0` copies are older. F3b links to `v0.27.2`.

Gates of F3b: `zig build test-expert-app`, `zig build release-check` (it must exit 0, with only
the `public_claims` warning), `zig build test-release-workflow`, `zig build test-docs-drift`,
`zig build check-spine`, then `bash scripts/verify.sh`. Under (b), add
`zig build release-provenance`, which passes only after a publish commit.

#### F3 review record (2026-12-01)

Fable returned 8 findings and Codex astra returned 8. Revision 2 accepts 15 in full and 1 in
part.

| Finding | Resolution |
| --- | --- |
| Fable 1: an inherited `ZTTP_EVIDENCE_PUBLISH` turns the compare off | Accepted. A compiled build option replaces the variable. |
| Fable 2: a swapped field mapping passes every check | Accepted in part: the render test with pairwise-distinct literals, and the lead swap probe. Rejected: a committed mutant row, because no mutant harness covers `packages/pi`, and distinct literals fail every swap. |
| Fable 3: one command heals a stale record | Accepted. Only the lead runs write mode, and the unit record lists each diff of `docs/evidence.json` (D-012). |
| Fable 4, Codex 1: a release rerun reuses `$work/cache` | Accepted. `release.sh` removes the cache, and the run gets the record as a file input. The cassette-input gap predates F3. |
| Fable 5, Codex 5: the `corpusUnion` reason was wrong | Accepted. The reason and the loss are corrected, and the count is 14 condition hashes. |
| Fable 6: Linux record bytes are not measured | Accepted. The lead runs one replay in the arm64 Linux container. |
| Fable 7: the write point, and the record on main between releases | Accepted. The write is the last statement of the headline test through the absolute root, and `cassette-recording.md` states the meaning of the record. |
| Fable 8: `[seed-coverage]` and the identity types lose their readers | Accepted. F3b deletes the print and the orphaned identity code. The `.gitignore` reason names the untracked-file refusal. |
| Codex 2: the variable and an off-headline consistent corpus | Accepted. The compiled option, and `OffHeadlineCorpus`. |
| Codex 3: the measurement gate does not run in compare mode | Accepted. The table is corrected, and the gate runs in both modes on the headline. |
| Codex 4: write mode off the headline | Accepted. Write mode refuses an off-headline, filtered, or partial run. |
| Codex 6: missed references | Accepted. F3b names `check-docs-drift.sh`, six solution files, three `CHANGELOG.md` links, the coverage comment, and the `plan_dag.md` row. |
| Codex 7: historical references in plans and solutions | Accepted as history: dated plans and `advisor-plans/` stay unchanged. |
| Codex 8: three fact corrections | Accepted. `release_check.zig` has 1,074 lines, the old pages stay at the tags that contain them, and checks 5-7 accept HEAD or an ancestor. |
| Lead, after the reviews: `check-spine` fails on symbol anchors to deleted code | Accepted. F3b rewrites the anchors in two solution files. |

## Closing

V1 (Opus, Fable, Codex astra): adversarial review of the combined diff with split briefs. Fable
attacks the argument with probes. Codex checks facts, ownership, and driver paths. Probe each
finding at its commit. A confirmed finding gets a failing test and a fix unit. Run probes
through `zts check --json`, `zts check`, `zts compile`, `zttp build`, `zttp serve`, and
`zttp dev`. Run `zig build test-analyzer-mutants` and `zig build test-proof-checker-mutants`
unfiltered. Time `zts check` and `zttp build` on the examples before and after with
`hyperfine -N -i`.

V2 (Sonnet): update `docs/decisions.md`, `CONCEPTS.md`, and the AGENTS.md files where a removed
feature or step appears. Update `../ZTTP-WEBSITE` for F1, with `static/sitemap.xml` dates and
`deno task verify`. Commit both repositories on local main. Do not push.

### V1 review results

The review covers `5f74f5a7..aae9aad2`, with 133 first-parent commits and
384 changed files. Three independent Sol reviewers covered the public
commands, the compiler and mutation gate, and the Expert evidence and
stored data. The lead checked their findings against the pinned revisions.

#### Fix units

Use the public regression probe for each fix. Run it before the change.
Apply the fix and run the probe again. Then run the affected named gates
and the canonical verifier. The plan DAG gives the next action.

| Fix unit | Result before the fix | Acceptance check |
| --- | --- | --- |
| Serve project context and schema paths | At `87da7212` and `aae9aad2`, a root manifest selects an entry below a nested manifest. Implicit `check` exits 0. Implicit `serve` and `dev` exit 1 with the nested manifest's property diagnostic. A relative manifest schema also fails when `serve` runs from the parent directory. Both cases pass at `bcfe7ee1`. | Run the root project through implicit `check`, `serve`, `dev`, and reload. Expect the same root settings. Check that an explicit handler path still uses the nearest manifest. Start the SQLite app from its parent and expect an HTTP 200 fixture result with both the manifest path and the explicit CLI override. |
| Inline serve imports | At `87da7212` and `aae9aad2`, a valid local import in `serve -e` exits 1 with ZTS063. The same code in a file passes. Both forms pass at `bcfe7ee1`. | Run both forms against the same HTTP fixture. Assert the response. Retain the typed parse and policy refusal cases for inline code. |
| Serve diagnostic output and template help | At `87da7212`, successful source fixtures report ZTS103 and ZTS628 twice. The runtime copy uses the `error:` prefix. The missing-file hint stays generic while `check` supplies a recovery instruction. The runtime template still advertises developer source options after its source path was removed. | Assert one correctly labelled warning or advisory and the existing fixture status. Assert an actionable missing-path diagnostic. Assert that the template help lists its supported commands and options. |
| Expert evidence publish guard | At `4113402b` and `aae9aad2`, `-Dtest-filter` selects the headline replay and `-Devidence-publish=true` still writes the record and exits 0. The isolated replay rewrote identical bytes. | The contradictory flags must fail before the replay and preserve the record. Run ordinary compare and the full offline publication control in a private checkout. |
| Expert intent executable | At `4113402b` and `aae9aad2`, an unfiltered run installed under a custom prefix skips intent checks and fails the measurement gate. When the default binary is also present, the selected replay runs with that binary. The test run does not key on the installed executable. | Run the full Expert suite with a private prefix and an empty default install directory. Confirm that every intent case uses the executable from that build. Confirm that a changed executable invalidates an earlier cached compare. |
| Expert evidence read and report | At `4113402b` and `aae9aad2`, removing the record makes the unfiltered step fail in the Zig cache check. The promised recovery instruction is absent. The stale-record line diff also has no termination when its two exhausted iterators appear equal. The latter is a source finding. | Delete a private record and expect the documented recovery instruction and exit 1. Check the first difference when either line iterator ends. Retain the stale and valid record checks. |
| Analyzer mutation timeout | The runner at `7716bf79` supplies a 900-second relative timeout to `std.process.run`. A harmless Zig 0.17.1 subprocess probe with periodic output ran past a 180 ms limit. The final process wait can also extend past the output deadline. No observed mutation row timed out. | Use a short supervised child with periodic output and a child that closes its streams early. Assert the timeout verdict and cleanup. Enforce one wall-time limit through process exit. Run the full analyzer mutation gate. |
| ZTS200 escaped literal text | At `c7a81212` and `aae9aad2`, the message prints the escaped type for 31 control characters and `?` for 32. The parent at `cead8a02` prints the whole decoded value. The type verdict stays ZTS200. | Check the text and JSON diagnostic at the boundary. Assert that both show the type in escaped form and keep the refusal code and location. |
| Repeated declaration lookup | Since `4ee6ab3f`, the declaration-count lookup returns null only when the scan finds no matching name. The next scan asks whether that same name exists. Its result cannot be true. | Remove that scan and its sole helper. Run the unfiltered analyzer suite and retain the public type-arity controls. |

#### Retained behavior and remaining evidence limits

The pinned CLI accepted the positive fixture through `zts check --json`,
`zts check`, `zts compile --verify --contract`, `zttp build --no-attest`,
`zttp serve --test`, and `zttp dev --test`. JSON check reported success
and no diagnostics. Serve and dev each passed one fixture case. The built
artifact returned HTTP 200 with the expected JSON body on loopback.

The pinned diff leaves the proof-checker leaf, prompt sources, offline
cassettes, Expert golden fixtures, policy hash, and semantics specification
unchanged. The F2 scripted client still enters the production Expert loop
and veto. Its local HTTP decode has separate tests. F4 retains the journal
and proof-ledger readers, retired-key revocation, `proofs watch`, and the
live-reload proof card. F5 retains fetch replay names. The runtime retains
readers for all eight legacy opcodes. The saved execution fixture directly
exercises `sub_num`.

The committed S2 public success fixture uses a graph and bypasses direct
resolution reuse. The earlier direct-build comparison at the S2 merge
covers 110 inputs. It found 77 matching artifacts and 33 matching
refusals. Artifact payload bytes and public output matched. The prior S7
comparison also has 39 focused CLI probes with identical output and
status. The remaining template text walk had no demonstrated verdict
difference. The unused security-probe identity and its reflective floor
retain the maintenance cost already recorded in F3b.

#### Gates and example timings

An empty-cache `bash scripts/verify.sh` exited 0 at `aae9aad2`. The
unfiltered `zig build test-proof-checker-mutants` also exited 0. It
passed its 242-test baseline and reported 193 kills and 9 declared
equivalents across 202 rows.

The unfiltered `zig build test-analyzer-mutants -Danalyzer-mutant-workers=4`
run exited 0. It killed all 66 variants across the analyzer, precompile,
and runtime tables. The baseline counts were 3,984 analyzer tests,
687 precompile tests, and 2,269 runtime tests with four skips. The three
tables matched the S4 checkpoint's baseline counts, row verdicts, and
named failures byte for byte after removing timings and progress lines.

Both versions used the ReleaseFast build. The before and after CLI
executables ran from the same copy of all 33 example inputs. Both
commands had matching exit codes for every input. The timed set contains
22 successful `zts check` cases and 23 successful `zttp build --no-attest`
cases. Hyperfine 2.0.0 ran with `-N -i --warmup 2 --runs 10`. The first
revision alternated for each timed pair. Each recorded exit code was checked.

The geometric means of the after-to-before median ratios were 0.995 for
`check` and 0.975 for `build`. In this run, the median ratios across cases
ranged from 0.872 to 1.049 for `check` and from 0.832 to 1.099 for `build`.
The table gives wall time in milliseconds for the successful pairs and
the preflight exit code for each remaining pair.

| Path under `examples/` | Check before | Check after | Build before | Build after |
| --- | ---: | ---: | ---: | ---: |
| `autoloop/handler.ts` | exit 1 | exit 1 | exit 1 | exit 1 |
| `fetch/weather-app.ts` | exit 2 | exit 2 | 11.96 | 11.69 |
| `fetch/weather-forecasts.ts` | 2.81 | 2.49 | 11.45 | 11.11 |
| `fetch/webhook.ts` | exit 2 | exit 2 | 10.62 | 10.56 |
| `handler/effects-capsule.ts` | 2.14 | 2.12 | 10.14 | 9.98 |
| `handler/feature-probes.ts` | exit 2 | exit 2 | exit 1 | exit 1 |
| `handler/handler-with-imports.ts` | exit 2 | exit 2 | 11.22 | 11.13 |
| `handler/handler.ts` | 2.14 | 2.17 | 10.34 | 10.08 |
| `handler/secret-leak.ts` | exit 1 | exit 1 | exit 1 | exit 1 |
| `handler/spec-fails-idempotent.ts` | exit 1 | exit 1 | exit 1 | exit 1 |
| `handler/spec-guardrails.ts` | 2.07 | 2.11 | 10.06 | 9.84 |
| `handler/sugar.ts` | 2.30 | 2.29 | 10.52 | 10.09 |
| `handler/utils.ts` | exit 1 | exit 1 | exit 1 | exit 1 |
| `modules-all/modules_all.ts` | exit 1 | exit 1 | exit 1 | exit 1 |
| `modules/modules.ts` | 2.18 | 2.22 | exit 1 | exit 1 |
| `patterns/annotate-not-assert.ts` | 2.12 | 2.10 | 9.98 | 9.86 |
| `patterns/boundary-types.ts` | 2.26 | 2.26 | 10.49 | 10.04 |
| `patterns/bytes-boundary.ts` | 3.09 | 3.06 | exit 1 | exit 1 |
| `patterns/derive-types.ts` | 2.12 | 2.19 | 10.20 | 9.79 |
| `patterns/discriminated-union-match.ts` | 2.19 | 2.21 | 10.37 | 9.97 |
| `patterns/infer-and-generics.ts` | 2.15 | 2.25 | 10.20 | 9.89 |
| `patterns/json-and-dict.ts` | 2.38 | 2.44 | 10.69 | 10.34 |
| `patterns/literal-types-no-enum.ts` | 2.14 | 2.13 | 10.10 | 9.94 |
| `patterns/nominal-brand.ts` | 2.26 | 2.28 | 10.47 | 10.14 |
| `patterns/recursive-json-value.ts` | 2.38 | 2.37 | 10.55 | 10.30 |
| `patterns/result-combinators.ts` | 5.83 | 5.82 | 18.19 | 17.86 |
| `patterns/unknown-and-guards.ts` | 2.18 | 2.19 | 10.01 | 9.75 |
| `patterns/validate-external.ts` | 2.20 | 2.22 | 10.14 | 10.09 |
| `routing/api-surface.ts` | 2.50 | 2.49 | 10.79 | 11.85 |
| `routing/guard-flow.ts` | 3.13 | 2.73 | 13.51 | 11.24 |
| `routing/match-handler.ts` | exit 2 | exit 2 | 10.21 | 10.22 |
| `routing/router.ts` | 2.48 | 2.51 | exit 1 | exit 1 |
| `sql/sql-crud.ts` | exit 1 | exit 1 | exit 1 | exit 1 |

## Owner decisions after research

The owner answered "as recommended" on 2026-11-28: option (a) of R1 and R2.

R1 (the TUI proof card). The TUI card is the display that `zttp dev` shows after each save.
`README.md` and `docs/user-guide.md` promise it. Its files are `proof_card_tui.zig` (928 lines)
and `counterexample_pipeline.zig` (170).
(a) Keep it, and take it out of F4. Recommended, because `dev` is a core command.
(b) Remove it, and change the `dev` output and both documents.

R2 (`proofs watch`). Commit `b8bddcdf`, one commit before this plan, made `proofs watch` read
appended ledger rows by offset. Removal deletes that work and the ledger follower (239 lines).
(a) Keep `watch`, and remove only `badge` and `export`. Recommended, because the owner chose to
improve `watch` on the same day.
(b) Remove `watch` too.

## Review record

Fable review of revision 1 (14 findings), all accepted:
1. T3 before F1 deleted a live mode: the order is now F1, T3, S4; T3 converts tests only.
2. F1 missed the graph path and the source forms: F1 now states one rule, the sites, the
   acceptance table, and the fate of `ResolveOptions.strict`.
3. T2 could not attribute a kill: rows now carry `killed_by`, `no_compile`, and timeout errors.
4. S3's benchmark could not see the opcodes: S3a now adds them on the benchmark path, with a
   numeric rule.
5. F2 changed what the seed tests assert: F2 now keeps the turns and the literals.
6. F3 graded itself: F3 now has a field census, the release-workflow gate, and the Binds edits.
7. Design units were not executor-ready: they are now marked "design" and get a review.
8. D1 moved printer text: D1 now fixes the printer and uses the replay as the D-012 gate.
9. S2 had no gate for compile output: S2a commits a differential baseline first.
10. T1 could pin present output: the oracle rule now requires a justifying rule; the
    `strict_checker.zig` lines move to T3.
11. T3 named a tools entry: the harness is now `ModuleAnalysisSession.initFull` in the
    pipeline tier.
12. S4's premise had two unnamed sites: S4 now confirms each site, and names the summary line.
13. S5's test could miss shapes: S5 now uses a census with a literal table, and defines
    "changes a verdict".
14. Missing items: `pipeline_tests.zig` joins T1a; `CHANGELOG.md`, `agents.json`, and the
    website edit join their units. The rename of 57 tests and S6 are dropped.

Codex astra fact-check of revision 1 (10 findings), all accepted:
1. Deleting the eight opcodes moves `semanticsHash()`: S3b stops their emission only.
2. F2 missed live gate dependencies and the two-fill hole test: added to F2.
3. S6 could not hold every restriction probe: S6 is dropped (also Fable 14).
4. F3 missed the provenance checks: they stay.
5. Check already compiles module graphs: S2 now describes both paths.
6. T3 crossed the test-root tiers: the harness lives in the pipeline tier.
7. S1 owners and the golden change: corrected; the golden regenerates by design.
8. F1 and S4 missed source owners and a `node_types` reader: added.
9. F4 missed tests and help text: added.
10. Counts: corrected (1,221 occurrences in 47 files across the repository; 12 comparisons in 8
    assertions; 43 rejection blocks; 13 scanning functions).

Dropped from revision 1, with reasons:
- S6 (restriction probes as corpus cases): the golden would hold the expected code a second
  time beside the doc cell, and the corpus gate cannot hold the probes' paths and companion
  files.
- The rename of 57 `prove-behavior:` tests: it changes no behavior and no oracle.
- One shared lowercase-hex validator: four copies of seven lines in four separate tool
  executables; a shared file costs more wiring than it removes.

## Progress

| Unit | Status | Commit |
|---|---|---|
| A0 | done: verify exit 0, 2,329 s under load | `526bd6e7` |
| T2 | done: `test-analyzer-mutants` exit 0 (floor 3,917/3,800; 4 rows: 2 killed, 2 `OPEN:` survivors, 0 problems; 162–194 s/row, mean 176 s with fresh per-row local cache); `test-proof-checker-mutants` exit 0 (202 rows, 193 killed, 9 equivalent); `verify.sh` exit 0 | `7716bf79` |
| T1a | done: exact oracles in `pipeline_tests.zig`, `parser/root.zig`, `parser/parse.zig`, and `http.zig`, plus 5 `T5` duplicate deletions (`bool_checker.zig` ×3, `parser/trivia.zig` ×1, `type_checker.zig` ×1); added 4 `T2` rows (`http-cache-status-text-401`, `parser-regex-literal-error-kind`, `parser-postfix-increment-error-kind`, `type-checker-chained-string-add`), all 4 empirically verified surviving pre-`T1a` `HEAD` (`7bcdf927`); `test-zts` exit 0; `test-analyzer-mutants` exit 0 (floor 3,912/3,800; 8 rows: 6 killed, 2 `OPEN:` survivors, 0 problems; 157–172 s/row); `verify.sh` exit 0 | `278b4337` |
| T1b | done: 17 assertions in `precompile_check_tests.zig` changed from `> 0` to exact values, each with a comment that cites its rule; the `mint` hole now asserts exactly `pure` and `deterministic`; 4 lines kept with a reason (private allocator state, two per-case lists whose literal diagnostics already fix the count, and a hole list that no rule fixes); new table `precompile_mutants.zon` with 3 rows, which `test-analyzer-mutants` runs after the analyzer table; all 3 rows survived the old tests (228–241 s/row) and all 3 are killed by the new tests (floor 685/680; 304–506 s/row; 0 problems); `test-precompile` exit 0; `verify.sh` exit 0 (2,773 s) | `0698a759` |
| T1c | done: 3 tests made exact: in `build_command.zig`, compile returns `verify_failed` with no bytecode and no evidence, and the check gives exactly one `ZTS302` (`docs/verification.md` section 1); in `runtime_http.zig`, the case-differing host gives exactly `null`; in `lockdown.zig`, a missing scan root fails the test; owner Decision 1 (a) on 2026-11-30: the mutant runner floor accepts skipped tests when none fail and the passing count reaches the minimum, and the runner reads the `test-cli` output; new table `runtime_mutants.zon` with 3 rows, which `test-analyzer-mutants` runs after the precompile table; all 3 rows survived the old tests (78–82 s/row) and all 3 are killed by the new tests (floor 2,319/2,300 with 4 skips; 65–66 s/row; 0 problems); `test-cli`, `test-zruntime`, and `test-expert-app` exit 0; `verify.sh` exit 0 before each commit | `7461330a`, `cead8a02` |
| D1 | done: a string literal type is checked like a value literal (ZTS013, ZTS045) and lowered by its decoded value; a legacy octal number type gets ZTS012 (`docs/ts-restrictions.md` rows); the literal type printer escapes under the closed escape set; 6 corpus cases (3 `parse/bad`, 2 `check/good`, 1 `check/bad`), all 6 failed before the fix; `minimum_cases` 212; R7c census counts 173 and 163; the identity golden gains the 2 good cases (64 inputs); reported, not fixed: `0b1`, `0o17`, `10n`, `1_000`, and `0x` in type position get ZTS001 where rows 79–84 give ZTS012; a template literal type keeps its raw text, so `` `a\x41` `` accepts the value `"a\\x41"`, refuses `"aA"`, and `` `a\q` `` gets no ZTS013; `test-diagnostic-corpus`, `test-ts-restrictions`, `test-zts`, `test-bytecode-identity`, and `test-expert-app` exit 0; `verify.sh` exit 0 | `c7a81212` |
| D1b | done: each template literal type part is checked like a value literal (ZTS013, ZTS045), with the refusal at the opening backtick, and lowered by its decoded bytes; `` \` `` and `\$` stay inside the part; the template printer escapes a part under the closed escape set, with `` \` `` and `\$` before `{`; 6 corpus cases (1 `parse/bad`, 2 `check/bad`, 3 `check/good`), all 6 failed before the fix; `minimum_cases` 218; R7c census counts 176 and 166; the identity golden gains the 3 good cases (67 inputs); the frontend quirk census pinned the defect (`` `\${string}` `` as a `\` part and a `string` slot) and now asserts one literal part `${string}`; the implementer used 59 of 50 calls and left its gate script running, so the lead ran every gate; `test-diagnostic-corpus`, `test-ts-restrictions`, `test-zts`, `test-bytecode-identity`, and `test-expert-app` exit 0; `verify.sh` exit 0 | `a4c94965` |
| D2 | done: `zts_cli.zig` lost its own `collectArgs`, which leaked the copied arguments on an allocation failure, and now calls `precompile_args.collectArgs`; a new `test-zts-cli` test builds `std.process.Args` directly and runs `checkAllAllocationFailures`; it failed without the fix (`MemoryLeakDetected`, 711 of 712 pass, 1 leak at the old `allocator.dupe`); `precompile_args.collectArgs` needed no change; the `cli_shared.zig` copy stays out of scope; the alias is `pub`, because `zts_main.zig` at the repository root calls `zts_cli.collectArgs`; neither plan gate compiles that file, so the first `verify.sh` run failed to compile it, and the lead fixed it; the implementer used 14 of 25 calls; `test-zts-cli` and `test-precompile` exit 0; `verify.sh` exit 0 | `eb5883ff` |
| C1 | done: deleted the four unreferenced declarations `PolicyFormatError` (`self_extract.zig`), `GraphCheck.entryFileImports` (`precompile_graph_check.zig`), `HandlerInstance.loadPreparedEvalWithCaching` (`handler_instance.zig`; `loadPreparedEvalWithCachingAlloc` stays, `runtime_pool.zig` calls it), and `Parser.decodeUnicodeEscape` (`parser/parse.zig`), and the two orphan reason blocks in `scripts/manual-scripts.allow`; 68 lines removed, none added; a whole-tree `git grep` found no other reference to any of the four; `GraphCheck.entry_imports` stays live through `precompile_check_run.zig`; the implementer worked in a worktree from local main and used 9 of 20 calls; `zig build test` exit 0 inside `verify.sh`; `verify.sh` exit 0 | `83d763d4` |
| S1 | done: deleted the pattern table from the bytecode, the bytecode cache, the span walker, and `object.zig`; `buildPrebuiltResponse`, `analyzeDirectReturn`, `AotInfo`, the route `aot` flag, `countAotPatterns`, and the `has_default_response` plumbing are gone; `analyzeAot` became `analyzeRoutes` and `destroyRoutes`; `PatternDispatchTable`, `HandlerPattern`, and `HandlerAnalyzer` stay, because `contract_builder.zig` reads them for `contract.routes`; `"aot"` stays reserved in `module_manifest.zig`; `FORMAT_VERSION` is 8; the plan premise on `full_v1.json` and `full_v2.json` was wrong: `contract_census.zig` embeds them as writer output, so they lost the `aot` entries (owner Decision 1 (a)), and byte-identical copies of the old files, `legacy_aot_v1.json` and `legacy_aot_v2.json`, feed a new parse test that passed before and after the deletions; the parser already ignores unknown keys; the identity golden keeps its 67 inputs and 63 hashes moved; the first `verify.sh` run failed only in `precompile.zig` "serialized bytecode matches the committed goldens", because both inline fixtures lost 2 bytes of pattern count per function, and no plan gate runs `test-precompile`; the lead pasted the 2 printed hashes; pinned contract and certificate values moved by the removed 15-byte `"aot": null` line in `build_command.zig`, `pipeline_tests.zig`, `compiler.zig`, and `typed_frontend_tests.zig`; the writer key floors measure 132; the implementer used 84 of 80 calls and did not run `test-zruntime`, `test-cli`, or `test-expert-app`, so the lead ran them; `test-zts`, `test-contract-golden`, `test-bytecode-identity`, `test-zruntime`, `test-meta-drift`, `test-cli`, and `test-expert-app` exit 0; `verify.sh` exit 0 | `455c738a` |
| S5 | done: one function, `module_facts.resultCall`, decides whether a call returns a Result, and `result_globals` moved to `module_facts.zig`; `BoolChecker.isResultCall`, `HandlerVerifier.resultCallee`, and `Lowerer.isResultCall` call it; the slot list `module_result_fn_slots`, `resultGlobalName`, `ResultCallee`, and `Lowerer.atomName` are gone; `resultReference` and `referenceOf` stay, because they look up tracked Result bindings and do not classify calls; a probe over 114 cells before the change found one disagreement: `BoolChecker` answered no for a direct call of `requestJson` or `requestText`, and after the change all three classifiers answer yes; no verdict can move, because `BoolChecker` consults the classifier only when `inferType` gives `.object`, and a call of an undeclared global never gives `.object`; a call through a local `const` alias is classified no, and the profile refuses that alias (ZTS217 for an import, ZTS303 for a global), so it is not a fail-open; a parameter that shadows an import name is refused at parse (ZTS069); two census tests in `module_facts.zig` cover every builtin export (26 Result exports) and both globals; the mutant `!= .result` to `== .result` in `resultCall` fails the census; the row `bool_checker.zig scanImports catch-poison@2` left `scripts/proof-swallow.allow`, because its catch is gone; no `.diag` golden, contract golden, or proof-ratchet row moved; `test-zts`, `test-diagnostic-corpus`, `test-proof-ratchet`, `test-proof-checker`, `test-contract-golden`, `test-bytecode-identity`, `test-expert-app` (replay, no re-record), `test-precompile`, and `zig build` exit 0; `verify.sh` exit 0 | `ab2e5e5a` |
| F4a | done: the `prove-behavior` command is gone: `packages/tools/src/prove_behavior.zig` (256 lines), its import and registry row in `zts_cli.zig`, and its case and argument branch in `cli_abuse_check.zig` (now 39 cases); `ContractProof.claimScope` in `root.zig` and `claimScope` in `contract_diff.zig` lost their only production caller, so the lead deleted both with their test assertions; `ContractProof.level` stays; the one remaining `claimScope` text is a JSON fixture string in `proof_ledger.zig`, which is reader data; comments in `pr_gate.zig`, `contract_diff.zig`, and `precompile_check_tests.zig` no longer name the command; `docs/cli.md`, `docs/proofs-and-receipts.md`, and `docs/verification.md` no longer name it; the command count fell to 32, so the floor in `check-docs-drift.sh` moved from 33 to 32; the implementer used 43 of 40 calls; the first `verify.sh` run failed only in the formatting route, because the lead deletion left two double blank lines in `contract_diff.zig`, and `zig fmt` removed them; `test-docs-drift` and `test-gate-floors` exit 0; `verify.sh` exit 0 | `ecd61419` |
| F4b | done: the `edit-simulate` command is gone: its registry row in `zts_cli.zig`, and `runWithArgs`, `runWithArgsWriter`, `readStdinJson`, `printHelp`, and `writeProjectContextFailure` in `edit_simulate.zig`; `simulate`, `writeResultJson`, `readAllStdin`, and `max_stdin_json_bytes` stay, because the pi tools and `zts agent` call them; `writeCommandAnalyzerError` no longer starts in JSON mode for that command, and `--before` left its value-skip list, because no remaining command accepts it; the test "simulate refuses a configured policy it cannot load" also checked `simulate`, and no other test covered that refusal, so the lead restored that half; a compile-error probe showed that `test-zts-cli`, `test-canonicalize`, and `test-agent-protocol` compile it; the `canonicalize` help text and one comment in `precompile_check_run.zig` no longer name the command; seven comments that name the edit simulation stay; `docs/cli.md` and `docs/internals/zts-expert-contract.md` no longer name it; the command count fell to 31, so the floor in `check-docs-drift.sh` moved from 32 to 31; the implementer used 43 of 40 calls; `zig build`, `test-zts-cli`, `test-cli`, `test-cli-abuse`, `test-docs-drift`, `test-expert-app`, and `check-spine` exit 0; `verify.sh` exit 0 | `f7402434` |
| F4c | done: the autoloop is gone: `packages/pi/src/autoloop.zig` (1,641 lines), `session_state.zig` (258), `witness_replay.zig` (323), and `packages/runtime/src/witness_replay_lib.zig` (82), the `--goal` flag family and `runAutoloop` in `app.zig`, the replay hook in `dev_cli.zig`, and the `goal_without_model` golden; `zttp expert --goal x` now exits 1 with "zttp expert does not accept flag '--goal'"; the journal writer no longer emits `autoloop_outcome`, so `EventRecord` became `union(enum)` and `EventKind` keeps the read-only kind for old journals (D-017); the new test "the journal reader returns the kind of an old autoloop_outcome event" reads a literal frame in the old writer field order; that test was not run before the deletion, and the reader parse arm is unchanged; `isGoalDriveable` and `supported_goal_list` left `property_goals.zig`, and `classify` still asserts the same facts; the lead deleted `pi_goal_check.evaluateSource`, which lost its last production caller, moved one test helper to `pi_goal_check.tool.execute`, and reworded stale autoloop comments in seven files; an orphan census over the external calls of the four deleted files found no other orphan; the website homepage no longer lists `--goal`; the implementer used about 45 of 40 calls; `zig build`, `zig fmt --check`, the `--goal` probe, and website `deno task verify` exit 0; `verify.sh` exit 0 (1,824 s) | `3a7795a6` |
| F4d | done: `zttp proofs export` and `zttp proofs badge` are gone: their subcommand arms, help text, `ExportFormat`, `exportCommand`, `badgeCommand`, the markdown, HTML, and SVG renderers and their private helpers in `proofs_cli.zig` (780 lines), and `error.InvalidFormat`, which nothing else raised; `resolveRefOrExplain` and `renderHistorical` stay, because `show` and `diff` use them; 15 tests went, and each asserted only export or badge behavior; both subcommands now exit 1 with "zttp proofs: unknown subcommand"; `list`, `show`, `diff`, `watch`, `bundle`, `verify`, `gate`, and the TUI proof card stay (R1, R2); the `proof_surface` release check no longer requires "badge"; `dev_cli.zig`, `cli_help.zig`, `docs/cli.md`, and comments in `pr_gate.zig` and `upgrade_verifier.zig` no longer name them; the website names neither; the docs-drift floor stays at 31; the implementer used 48 of 40 calls and reported 17 deleted tests where the diff shows 15; `zig build`, `test-cli`, `test-cli-abuse`, `test-docs-drift`, `test-expert-app`, `test-release-check`, `zig build test`, `check-spine`, and `zig fmt --check` exit 0; `verify.sh` exit 0 (1,456 s) | `7b9480e9` |
| F2 | done: the stand-in seed tests no longer run an HTTP playbook server; `ScriptedClient` in `standin_tests.zig` is a `loop.ModelClient` that returns the turns of the old seeded and hole arms, and sends each tool call through `propose_change_set.maybeRemap`, so the real loop, registry, tools, and veto judge the same replies; `packages/pi/src/standin/{server,request,playbook,range,prompt_grammar,source_grammar,main}.zig`, `standin_main.zig`, `packages/pi/docs/standin-range.md`, the `zttp-standin` step and executable, its `agents.json` row, and the `standin_range_doc` option are gone; `defect_seeds.zig` and `hole_seeds.zig` are unchanged; the tests of the playbook itself went, among them "a foreign source gets a miss", because the behavior that they checked left with the playbook, and so did the range tests (prompt catalog, paraphrase routing, negative corpus, call order, and the others that the brief lists); the three seeded-arm tests and both hole tests keep every literal assertion; new assertions: the retry arm asserts that the rejection that the client receives on the retry call holds the seed's code (`pinnedFirstProofCode` became `pub` for this, because one seed shows ZTS306 first), the compiler-repair arm asserts that the final transcript names the code, and the salvage arm has no observable that carries the code, so it asserts none; "every defect seed reproduces..." now asserts that its count equals the table and is at least 60; the reachability test lists 4 sources, and its floor is 9 (before: 55/55 over 12 sources); `[seed-coverage]` is unchanged: 60 seeds, 56 rules, 55 verified, ZTS508 unseeded; the gate lines show retry 50/50, compiler repair 4/4, salvage 6/6, and reachability 9/9; a new loopback test in `providers/local/client.zig` decodes one complete Chat Completions reply into a tool call; the `production_branch_metric.zig` fixture names `packages/pi/src/loop.zig` in place of `standin_main.zig`, which keeps one pi path in the list; the `packages/pi/AGENTS.md` invariant about baseline recovery left with the stand-in author, and the new invariant states that each seed arm runs the real loop and veto behind the scripted client; the lead removed the two deleted files from the `binds:` list of `docs/solutions/logic-errors/empty-baseline-made-a-file-destroying-edit-prove-clean.md`, kept the `loop.zig` binding, and kept the body as history; `defect_seeds.findById` has no caller now and stays, because the plan keeps `defect_seeds.zig` unchanged; the lead removed an unused parameter and a stale comment; the implementer used 91 of 90 calls, and twice saw "no such step: test-standin" right after an edit, which an immediate rerun did not show (cause not known); `zig build`, `test-standin`, `test-expert-app`, `test-residual-guards-drift`, `test-convergence-emitter`, `test-production-branch-metric`, `check-spine`, and `zig fmt --check` exit 0; `verify.sh` exit 0 (1,563 s) | `db3c06d4` |
| F3a | done: `docs/evidence.json` is new, and the replay wrote it in write mode, not by hand; its values: corpus version `70fdb6e5...` (equal to `docs/coverage.json`), `deepseek`, `deepseek-v4-flash`, 13 cases, 6 raw first-draft passes, 6 first-attempt greens, 11 final greens, median 4 roundtrips, 11 of 13 intent passes, 56 rules, tripped ZTS400, ZTS500, ZTS502, 53 untripped, off-registry ZTS001, ZTS002, ZTS056, ZTS065, ZTS203; `-Devidence-publish=true` is now a compiled option of the `test-expert-app` root, and nothing reads `ZTTP_EVIDENCE_PUBLISH`; outside write mode the run takes the record as a file input, so a changed record reruns a cached replay; on the headline the replay compares the record bytes (`EvidenceRecordUnreadable`, `EvidenceRecordStale`), refuses a corpus off the headline model (`OffHeadlineCorpus`), and fails the measurement gate in both modes (`MeasurementGateFailed`); write mode refuses a filtered, partial, or off-headline run (`EvidenceWriteRefused`); a literal render test gives each summary field a distinct value; the compare of `docs/coverage.json` is no longer called, and the old pages and markers stay until F3b; `release.sh` removes `$work/cache`; D-012 binds `docs/evidence.json`; lead probes: a stale record with `ZTTP_EVIDENCE_PUBLISH=1` exported fails with `EvidenceRecordStale` at line 8; a swap of the `finalGreens` and `intentPasses` sources fails the render test, and the compare alone does not catch it, because both values are 11; a filtered write refuses, and the record does not change; an arm64 Linux container replay from a clean clone exits 0 in 140 s, so the Linux render equals the committed record bytes; the `OffHeadlineCorpus` path is not probed, because it needs an off-headline corpus; the lead removed one alias variable; the implementer used 53 of 70 calls; `test-expert-app` in write mode and twice in compare mode, `test-release-workflow`, `check-spine`, `zig build test`, and `zig fmt --check` exit 0; `verify.sh` exit 0 (2,046 s) | `4113402b` |
| F3b | done: the old evidence stack is gone: `tooling/{evidence_publish,evidence_marker,coverage_union,release_provenance}.zig`, `scripts/{update-coverage,update-convergence,check-convergence-emitter,test-evidence-marker}.sh`, and `docs/{convergence,coverage}.{md,json}` (12 files); the eight steps `evidence-publish`, `test-evidence-publish`, `release-provenance`, `test-release-provenance`, `coverage-union`, `test-coverage-union`, `test-convergence-emitter`, and `test-evidence-marker`, their `agents.json` rows, the five `test_step` dependencies, the `evidence_stream_probe`, the release route, and the `release_provenance` passport check are gone; the replay no longer prints `[codegen-convergence]` or `[proof-coverage]`, and its kept coverage lines print as `[coverage]` and `[coverage-calibration]`; `test-standin` no longer prints `[seed-coverage]` and keeps its census assertions; `assertCoveragePageCurrent`, `markerJson`, `publishableEvidence`, the manifest, intent-suite, probe, threshold, source, catalog, and compiler identities, and their tests are gone; `expert_evidence_identity.zig` keeps the headline-input and security-probe identities (982 to 281 lines); the links to the removed pages and the `.zig#symbol` anchors to deleted code in eight solution files and three `CHANGELOG.md` links became `v0.27.2` tag URLs, and the lead added a `#L` line fragment to each anchor URL, so that it names its symbol again; the lead moved the `CHANGELOG.md` entry from Changed to Removed, removed a stale publisher comment from `scripts/manual-scripts.allow` and the stale words "the stand-in author" from `build/tooling.zig`, and replaced "carries its own proof" in `docs/internals/testing.md` with what the replay checks; open: `expert_security_probes.identity()` and `securityProbeCorpus` have no production caller now; their removal leaves one identity, below the floor of 2 of the comptime domain guard, so it waits for a decision on that guard; the implementer used 83 of 90 calls; `zig build`, `test-expert-app` (13 of 13 cases, the record compare passes), `test-standin`, `release-check` (only the `public_claims` warning), `test-release-workflow`, `test-docs-drift`, `test-step-coverage`, `test-native-gates`, `test-proof-swallow`, `check-spine`, `zig build test`, and `zig fmt --check` exit 0; `verify.sh` exit 0 (2,015 s) | `75f87d48` |
| F1a | done: under the M1 probe (`.strict = true` and a refusal on `strict_error_count`), `test-cli` failed 52 of 770, as in M1; most fixtures use a virtual path (`<handler>`, `<inline>`, `<eval>`), which the probe leaves untyped, so annotations alone fixed 2; the implementer extended the probe to type virtual source, as F1d will, and then 7 remained; the conversions: `(req: Request): Response` annotations in `runtime_pool.zig`, `server.zig`, `replay_runner.zig`, `test_runner.zig`, and `engine_adapter.zig`; `fetchSync` became `fetch` from `zttp:fetch` in the two shutdown-grace tests and the outbound arena test (renamed "outbound fetch ..."); three `lifetime_guard_cases` moved from the `JSON` object to `parseJson` and `stringifyJson` from `zttp:json`, so they now measure that module's natives, not the `JSON` object's; one `String(lat)` and one `?? ""`; every expected status and body is unchanged; `examples/handler/feature-probes.ts` gained annotations and a `Proof<Response, "result_safe" \| "optional_safe" \| "canonical">` capsule, and `zttp check` exits 2 (two ZTS401 warnings); its 9 tests and its census row pass unchanged; `scripts/test-examples.sh` checks it now (floor 61 to 62), its bytecode golden line moved from `refused SoundModeViolation` to a hash and no other line moved, and the flow precision manifest keeps it excluded as a probe, not a representative handler (lead wording); open for F1c and F1d: 7 `test-cli` tests still fail under the extended probe: two pin that a prepared source with a type error runs (`replay_runner`, `test_runner`), one pins the `any` refusal of a reload after such a source (`runtime_pool`), and four reach a runtime guard only through a refused form (the type-fault line in `engine_adapter`, four `Request`/`Response` constructor rows of `lifetime_guard_cases` used by two tests, and the six module-state `escape_cases`); the implementer used 81 of 80 calls; `zig build`, `test-cli` (769 passed, 1 skipped), `test-examples` (62 of 62), `test-bytecode-identity`, `test-proof-swallow`, `check-spine`, `zig build test`, and `zig fmt --check` exit 0 without the probe; `verify.sh` exit 0 (1,590 s) | `989cc43d` |
| F1b1 | done: `TestHttpServer.join` sends the wake-up connection before it joins the server thread, and `finish` sets `stopping` and calls `join`; the new test "test server join fails when no request arrives" hung 87 s in `join` before the fix and returns `error.InvalidTestRequest` in 2 s after it; under the extended M1 probe (typed virtual source, `.strict = true`, and a refusal on `strict_error_count`) with the waking join, `test-zruntime` failed 81 of 383 (76 in `zruntime_tests`, 5 are F1a open items); F1b1 took the first 41, which end at "a handler database opens in WAL mode", and converted 23 with `(req: Request): Response` annotations; the six `fetchSync` tests now call `fetch` from `zttp:fetch`, which reaches the same `fetchAndRecord` native outside replay, so the global `fetchSync` keeps no direct test; every expected status, body, and error is unchanged; after the conversion 58 fail under the probe: 40 after the cut (35 in `zruntime_tests` and the 5 F1a open items) for F1b2, and 18 open items that reach a runtime guard only through a refused form: the proof-explained 500 of a runtime type fault, an error inside a `map`, `filter`, `reduce`, or component callback, and the soundness incident log (6, ZTS201); a request timeout inside `map` and two `httpRequest` native-binding tests (3, ZTS629); two non-Response `return 42` tests and the body-consumption reset (3, ZTS204); the `Request` and `Response` factories, the canonical status text, and the single-use body readers (3, ZTS214); the `fetch` invalid-init errors, the `Bytes` against number body, and the `cacheStats` scoping (3, ZTS203); they wait for Decision F1-1; the implementer used 74 calls by the harness count (82 by its own count) of 80; `verify.sh` exit 0 (1,839 s) | `0254ea68` |
| F1b2 | done: under the extended M1 probe, `test-zruntime` failed 58 of 383 at `0254ea68`, as recorded; F1b2 typed 30 of the 35 failing `zruntime_tests.zig` tests from "a read-only handler database still serves reads in rollback mode" on, and 28 fail under the probe now: the 18 F1b1 and 5 F1a open items and 5 new ones; the new open items: two `fetchWithRetry` credential refusals reach their guard only through a method outside the typed union (`method: 1` and `"put"`), two outbound adapter tests call the unpublished ambient globals `httpRequest`, `JSON`, and `fetchSync`, and `httpRequest` has no module replacement, and one test pins that a prepared source with `const value: number = "ok"` loads (class a); `fetchSync` became `fetch` from `zttp:fetch` in six tests; "fetchSync sends request data and exposes response helpers" now reads `resp.json()` and re-serializes it with `stringifyJson` for `rawBody`, because the body is single-use and the typed `parseJson` form was refused under the probe, so this test no longer calls `resp.text()` (the fetch tests in `runtime_pool.zig` and `server.zig` still do); the inline weather fixture tests the status range, not `upstream.ok !== true`, because untyped inline source refuses `!upstream.ok` (ZTS102), and the replayed statuses 200 and 503 give the same result; every expected value and test name is unchanged; the 8 untyped fixtures of `compile_benchmark.zig` are typed, and the `.check` profile reports 0 diagnostics for each (before: `tiny_hello` 1, `small_arith` 1, `medium_object_ops` 12, `large_module` 28, `explicit_text_joins` 1, `member_chains` 2, `module_imports` 3, `html_component` 3), so that profile now measures accepted source; to reach 0, `logInfo` and `nanoid` gained their required arguments, `first.name` and `xs[0]` gained a default, and the components return `unknown`; the implementer's `bench-check` failed twice on `intArithmetic` only (18.65% and 13.56% below the baseline) at load averages 24.37 and 14.27, and F1b2 changes no runtime code; the lead reran `bench-check` at load average 2.98 after `verify.sh`, and it passed (9 benchmarks, geomean 1.01282, regression 0.00%); the implementer used 90 calls by the harness count, over its budget of 80; `zig build`, `test-zruntime`, `test-compile-bench`, `test-proof-swallow`, `check-spine`, `zig build test`, and `zig fmt --check` exit 0 without the probe; `verify.sh` exit 0 (1,887 s) | `88ba708d` |
| F1c | done: the lead measured the rest of M1 at `88ba708d` under the extended probe; the `scripts/*.sh` heredocs, `smoke-v1`, `smoke-getting-started`, `test-panic-isolation`, and `test-examples` passed, so F1c had two items: 21 failing `server_test.zig` tests and the census row for `examples/handler/utils.ts`; for that measured scope the budget went from 40 to 60 calls; under the probe the unfiltered `zig build test` failed 29 distinct tests before (21 in `server_test.zig`, the census, and 7 F1a items) and 13 after (the 7 F1a items and 6 open items); F1c typed 15 tests and the shared `slow_*_handler` and `rate_handler` fixtures, and also the 4 inline handlers in the same file that already passed; three fixtures declare `Proof<Response, "result_safe">`, because the default proof profile reports ZTS500 without a capsule (the F1a precedent); `rate_handler` binds the `rateCheck` result before it reads `.ok` (ZTS303); expected values and test names are unchanged; open for F1d: 5 class (b) tests reach a runtime guard only through refused source (the closure that escapes a block, ZTS217, with no typed form; `return 42` and `return 'plain body'`, ZTS204; the call of a non-function, ZTS600; the type-fault incident line, ZTS201 and ZTS600), and 1 class (a) test pins that a prepared source with a type error runs; `utils.ts` now uses `Nominal` brands, so ZTS061 is gone, and its importer `handler-with-imports.ts` builds `nominal<GreetingName>("world")`; `zttp check` on `utils.ts` still exits 1 (ZTS611 twice and ZTS500), because it is a helper module with no handler, so the `scripts/test-examples.sh` skip row stays and the check of the importer covers it (exit 2, one ZTS305 warning, as before); the census probe now returns any error other than `NoHandler`, so a refused helper prints its error name and not "move the file to `runnable`"; the bytecode golden moved only on the lines of those two files (`utils.ts` from `refused SoundModeViolation` to `refused HandlerNotFound`); the implementer used about 52 of 60 calls; `zig build`, `test-server`, `test-cli`, `test-examples`, `test-bytecode-identity`, `test-proof-swallow`, `check-spine`, `zig build test`, and `zig fmt --check` exit 0 without the probe; `verify.sh` exit 0 (1,643 s) | `18df6ef1` |
| F1d design | written, revision 2 after the Fable and Codex astra reviews; MD1 to MD8 measured, MD8 at `18df6ef1` under a probe of the runtime rule (38 failing tests and one bench fixture); waits for owner Decisions F1d-1 to F1d-4 | `20dd0124` |
| F1d1 | done: `HandlerInstance.compileUncheckedForTest` (a compile error outside tests) parses with the production parser, runs no checker, and returns serialized bytecode through the extracted `emitAndRun`; `unchecked_bytecode.zig` gives the bytes only when the error codes of `zttp check` equal the codes the test names, and refuses a source that the check accepts; the 31 class (b) tests load these bytes, 27 with a `guard` label and 4 with a `feature` label (`httpRequest`, `fetchSync`); under the F1d2 probe, the unfiltered `zig build test` and `test-zruntime` failed only the 6 class (a) tests, the ZTS052 routing test, and the bench fixture check, which names four fixtures (MD8 correction); five hand mutants are killed: four of the helper comparison and one wrong code list in a test; mutant M1b (the set comparison removed) survived until the lead added the wrong-code-list test; the implementer used 89 of 80 tool calls | `802cb78f` |
| F1d2 | done: `.virtual_javascript` is now `.virtual_typescript`, and `isTyped()` is true for it; a virtual path is still refused as an import, and `zttp check` still refuses the virtual kind with ZTS052 until F1d3; the `HandlerInstance` load runs typed analysis with `.strict = true` for a `.ts` file, inline code, and prepared eval, and a strict error refuses the load with `SoundModeViolation` and prints as a type error prints; `GraphFrontendValidation` checks types for every source and has the new field `check_strict`, which the runtime sets and the graph check leaves false; with `check_strict`, the hook runs the strict checker after the type and boolean checks, sets `refuse_untyped_operands` on the boolean checker, and keeps ZTS061 for the entry module only (`allow_raw_exported_boundary` from `runtimePosition`); `ResolveOptions.type_env` has no default, so 11 test lines in `pipeline_tests.zig` name `null`; the class (a) tests: "replay runs a typed prepared source and refuses a type error in it" (`error.ReplayVerificationFailed`), "handler tests run a typed prepared source and refuse a type error in it" (`error.TestsFailed`), the `runtime_pool.zig` test (`error.SoundModeViolation`, name unchanged), "Server.start retains typed prepared evaluation through its handler pool and refuses a type error" (`error.SoundModeViolation`), "virtual source and prepared evaluation refuse an any annotation and a type error as a file does" (`error.SoundModeViolation` for `<eval>`, `handler.ts`, and prepared eval), and "prepared evaluation checks the entry source against its imports" (`error.TypeCheckFailed`); each keeps a typed control that runs; the ZTS052 routing test asserts that `is_typescript` is true for a virtual path, and the ZTS052 refusal stays; the bench fixtures `gcPressure`, `httpHandler`, `jsonOps`, and `httpHandlerHeavy` bind `const size: number`, and `jsonOps` and `httpHandlerHeavy` narrow the JSON text with `typeof` and use `!isDict` and `!Array.isArray`; the `-e` examples in `release.sh`, `docs/cli.md`, `docs/user-guide.md` (2), and the serve help text are typed; `api-reference.md` lists the error classes that the runtime refuses and does not refuse; the new acceptance table in `server_test.zig` has 2 rows (inline code, a file with one import) and 3 columns (ZTS601, ZTS613, ZTS629), each fault gives `SoundModeViolation`, and each control loads; the lead found one test outside the planned list: "loadCodeNoHandler supports imported benchmark-style scripts" failed, because its imported `dep.ts` had an unannotated function (ZTS601 in the graph hook, which the F1d1 probe did not have), and the lead typed that function; lead checks: no line with `unchecked-bytecode`, `uncheckedBytecodeForTest`, or `loadUncheckedForTest` changed; two hand mutants are killed by the acceptance table: the runtime resolve with `.strict = false` loads the inline ZTS601 fault, and `check_strict = false` loads the imported ZTS601 fault; the `release.sh` `-e` source served HTTP 200 with `{"ok":true}`, and the untyped source exited 1 with ZTS601 at `<inline>:1:17` and `error.PrewarmFailed`; `bench-check` failed at the base `802cb78f` and with F1d2 at load averages 3 to 4, each time on one benchmark (`intArithmetic` 17.23% at the base; `intArithmetic` 11.63%, then `jsonOps` 12.07%, with F1d2); an alternating A/B of 10 rounds at load averages 21 to 23 gave a `jsonOps` median of 1.99M ops/s for the old fixture on the base binary and 1.90M for the new fixture on both binaries, so the runtime change does not move it and the `typeof` check costs about 5%; open for F1d3: a type or strict error in an imported module prints only "Multi-module compilation failed" with no diagnostic text, the ZTS601 diagnostic of a refused `-e` source prints twice before `PrewarmFailed`, and the test name "flow loading of a single module borrows a virtual JavaScript parser ..." in `precompile_check_tests.zig` keeps the old kind name; the budget went from 80 to 100 calls at dispatch, and the implementer used 105; `zig build`, `test-server`, `test-cli`, `test-zruntime`, `test-examples`, `smoke-v1`, `test-expert-app`, `test-proof-swallow`, `test-module-boundary`, `zig build test`, and `zig fmt --check` exit 0; `verify.sh` exit 0 (1,597 s) | `bcfe7ee1` |
| F1d3 | done: the new `packages/tools/src/check_context.zig` holds `CheckContext`: `load` reads the policy of the project manifest nearest to the handler, an explicit SQL schema wins over the project `sqlite`, `options` gives the `CheckOptions` of `zttp check`, and `printProofCard` prints the card; `zttp check` and the live reload use it, and the reload reads the policy again on each load; `checkServeSource` in `serve_policy_analyzer.zig` runs the full check of `zttp check` on a file, `-e`, and inline source before the pool starts, refuses any error with `SourceRefused`, skips embedded bytecode and an appended payload, and installs the policy for a file only; `zttp-runtime serve` refuses a source handler and names `zttp serve` and `zttp build` (Decision F1d-3); the `zttp dev` preflight (`runDevPreflight`, `loadConfiguredPolicy`, and their tests) is gone, because the serve child runs the check; `zttp check` checks a virtual path as typed source through the new `DirectCheckSource.initVirtualInPlace`, and only the unsupported kind gives ZTS052; the retired census in `runtime_cli.zig` iterates the 8 members of `retired_authority.retired_modules` and refuses each one directly and through a local dependency; the `smoke-v1` table has the rows file, import, and eval and the columns ZTS601, ZTS613, and ZTS629, each fault exits 1 with its code and no pool, and each control passes its fixture; `smoke-v1` also refuses `requiredProperties` that the handler does not prove under check and serve, and refuses `zttp-runtime serve` of a source file; the two F1d2 open items about output are closed: the import row prints the code of an error in an imported module, and a refused `-e` source prints ZTS601 once; the test name with "virtual JavaScript parser" is now "virtual source parser"; deviations: the `source_frontend.zig` edit was outside the brief, and the budget went from 80 to 110 calls at dispatch, and the implementer used 110; lead fixes: (1) `examples/modules-all/modules_all.ts` is refused by `zttp check` with ZTS400, ZTS501, and ZTS500, so its `test-examples` row now asserts the serve refusal with ZTS400 through the new `serve_refuses` helper, `examples/README.md` says so, and the fake `zttp` in `test-gate-floors.sh` refuses that one example; (2) `zttp dev` with no path outside a project printed "zttp serve: NoHandler" after the preflight deletion; the new `smoke-v1` step "dev outside a project prints a project diagnostic" failed on that binary, and `requireProjectWithoutPath` in `dev_command.zig` restores "No zttp.json found"; (3) the dead `ConfiguredPolicy`, `configuredPolicy`, `policyOf`, and 3 tests in `serve_policy.zig` are gone, and the nearest-manifest test moved to `check_context.zig` with a new test for the reload and the schema order; lead checks: the hand mutant "serve ignores `totalErrors`" fails `test-cli` in the retired census and the policy refusal test; no changed line touches the class (b) tests; `zttp dev` on a ZTS601 project exits 1, prints the diagnostic and the card once, and does not restart the child; `zttp test` in a new `zttp init` app exits 0 and prints one card; open: `zttp test` runs the check twice (its own check, then serve), which costs time but prints no duplicate; a project policy under `-e` is checked but not installed, as before; `zig build`, `smoke-v1`, `test-examples`, `test-zts-cli`, and `test-cli` exit 0; `verify.sh` exit 0 (1,644 s) | `87da7212` |
| F1d4 | done: `validateSourceAuthority`, `printParseRefusal`, `renderParseRefusal`, and `refuseRetiredSourceImports` are gone from `runtime_cli.zig`, with the serve call and the `zts` import; `extractPreparedEvalContract` and its one test are gone; two helpers lost their last caller and are gone: `DirectCheckSource.initPreparedEvalInPlace` and `retired_authority.isRetiredModule` with its test; the lead also removed the `prepared_eval` parameter of `extractMultiModuleContractWithEntry` and the wrapper `extractMultiModuleContract`, because the one remaining caller passed `false`; the test "source startup reports a parse refusal ..." is now "serve refuses an -e source with a parse error" through `serveCommand`, and the test "source startup reports a sound-mode violation before a retired module" is gone, because the census and the `smoke-v1` table cover both classes; the new `smoke-v1` step "serve -e refuses a parse error and prints its code and location" expects exit 1, ZTS047, `<eval>:1:77`, and no pool; `docs/cli.md` now says that serve runs the check of `zttp check`, and `docs/user-guide.md` says that serve and dev refuse a handler that does not prove `requiredProperties`; D-022 is in `docs/decisions.md` under the new section Serve, because the spine requires ascending ids; the CHANGELOG entry states the lost sentence "Source uses retired runtime authority"; the two `validateSourceAuthority` anchors in the 2026-11-15 plan are now `v0.27.2` tag URLs; no allowlist row changed; lead probe: `zttp serve` of a handler that imports `zttp:durable` exits 1 with "import error: unknown module 'zttp:durable'"; the implementer used about 30 of 50 calls and handed back before its gates finished; `zig fmt --check`, `check-spine`, `test-proof-swallow`, `test-module-boundary`, and `test-cli` pass; `verify.sh` exit 0 (1,457 s) | `a987929e` |
| T4-5 | done. Public verdicts replace eight tests of private state for declarations and brands. Four new cases raise the diagnostic corpus floor to 232. The expert tool check agrees with the production checker on all 232 cases, including 187 with diagnostics. It reports 177 help plans. The bytecode gate matches all 69 inputs. The tests kill both new mutations, R7 and R10. The full mutation gate passes with 41 killed and two recorded open rows. `test-zts`, `test-diagnostic-corpus`, `test-bytecode-identity`, and `test-analyzer-mutants` exit 0. The empty-cache `verify.sh` run exits 0 in 1,723 s. | this commit |
| T4-6 | done. Eleven tests of private state leave the suite. Public checks cover type-only imports, type lowering, and the arrow header. A retained exact-span test detects the raw-span mutation. Two new corpus cases bring the count to 234. Both handlers return the expected HTTP status and body. The bytecode gate matches 71 inputs. The expert tool check reports zero differences from production. All nine new mutations fail their named tests. The full mutation gate passes with 50 detected mutations and two recorded open rows. `test-zts`, `test-diagnostic-corpus`, `test-bytecode-identity`, and `test-analyzer-mutants` exit 0. The empty-cache `verify.sh` run exits 0 in 1,061 s. | this commit |
| T4-7 | done. The predicate header uses the end of its source span for the narrowed type. Four other parser paths still use the trim helper. Three tests lose five assertions about the trimmed span. The mutation row for the deleted trim leaves the table. Three CLI cases match their earlier exit codes and JSON bytes. The valid guard returns HTTP 200 with body `x`. All 234 corpus cases and 71 bytecode inputs match. The full mutation gate detects 49 mutations and records two open rows. The empty-cache `verify.sh` run exits 0 in 2,102 s. This closes all 16 frontend units. | `bdbbca84` |
| T3a | done. An unfiltered baseline passed all 3,952 analyzer tests. The edit of 888 headers in 13 files failed two ZTS071 column assertions. The five-test typed pilot passed all 2,649 tests that ran, with 1,303 cached passes. The design gives 13 migration units and assigns the two open mutation rows. The empty-cache `verify.sh` run exited 0 in 3,777 s. | `24a776eb` |
| T3 `function_specs.zig` | done. Five typed tests cover clean and clock properties, fallthrough, recursion, closed helpers, and real imported effects. Two function-value fixtures assert ZTS217 at 2:1. A lower-level test retains their recursion verdicts. The old capsule tests miss the proof-name mutation. The new imported helper test adds the only failure beyond the eight existing failures. The compiler and umbrella pass all 2,650 tests that ran. The base, contracts, and engine roots reuse 1,303 cached passes. The layering check passes. The full mutation gate reports the new row killed and exits 0 in 15,055 s. The empty-cache `verify.sh` run exits 0 in 2,956 s. | `4f93a830` |
| T3 `handler_verifier.zig` | done. The strict production session checks 28 source fixtures. The fixtures cover guard scope, reassignment, returns, route ownership, and state writes. The optional-read mutant removes the only diagnostic at 5:48. With a fixed buffer, the typed session builds one index and allocates 169,540 bytes. Each control builds a second index and raises allocation to 170,365 bytes. Disabling the Boolean fallback adds one diagnostic to its public test. Lower tests retain allocation failures, loop transitions, and checks with earlier production refusals. All 3,953 analyzer tests and the layering check pass. The mutation gate kills all four named controls and exits 0 in 8,925 s. The empty-cache `verify.sh` run exits 0 in 1,201 s. | `adf15e40` |
| T3 `strict_checker.zig` | done. The strict checker tests account for all eleven absence-only assertions. The production session checks complete diagnostic lists for the migrated fixtures. A direct test checks the boundary without type data. The parser reports ZTS071 at 1:44 for the nested declaration. The ternary mutation adds an incorrect ZTS604 at 2:3 to the valid fixture. All 3,953 old tests pass with that mutation. Both new ternary tests detect it. The renamed refusal tests detect the existing entry mutation. All 3,954 analyzer tests pass. The layering check passes. The full mutation gate exits 0 in 9,197 s. The empty-cache `verify.sh` run exits 0 in 1,229 s. | `8d800661` |
| T3 `flow_checker_tests.zig` | done. Fifteen typed flow fixtures check source, sink, and persistent-read verdicts. The mask fixture proves `no_secret_leakage` at bound 4. At bound 5, flow clears that property and reports ZTS400 at 6:23. Unknown persistent reads leave both leakage properties unproven and produce an empty diagnostic list. All 3,954 baseline tests pass when the scope assignment is absent. The new capture test fails in the same control because the proof becomes false. All 3,957 analyzer tests pass. The flow census and layering checks pass. The full mutation gate detects the scope omission and exits 0 in 10,713 s. The empty-cache `verify.sh` run exits 0 in 1,872 s. | `c0a03be8` |
| T3 `flow_interp.zig` | done. Five typed source cases cover an alias write, a branch join, an exact public env name, and a module capture. The alias and env refusal each report ZTS400 with one env call and one presence constraint. The join reports ZTS400 with no constructive witness. The listed name and clean capture prove all flow properties with empty diagnostic lists. All 223 original tests remain, including direct allocation and transfer tests. The module capture omission fails one imported closure test in the old suite. It also fails the new single-module capture test in the isolated comparison. All 3,961 analyzer tests pass. All 640 flow probes match. The layering check passes. The mutation gate detects all 57 variants and exits 0 in 11,157 s. The empty-cache `verify.sh` run exits 0 in 1,277 s. | `bdf627a4` |
| T3 `path_generator.zig` | done. Four fixtures use typed path generation for a helper call, a request alias, a short circuit, and a loop. The helper case checks both cache calls in order. The new callback test checks exact method and URL constraints on the 201, 202, and 405 paths. The CLI runs all three paths successfully. When the callback record constraint is omitted, all 3,961 baseline tests pass. The new test fails because the 201 path has one constraint instead of two. The original literal callback, allocation, scalar, serialization, and loop-limit tests remain. All 3,962 analyzer tests pass. The layering check passes. The mutation gate detects all 58 variants and exits 0 in 10,106 s. The empty-cache `verify.sh` run exits 0 in 1,186 s. | `100ef5dc` |
| T3 `fault_coverage.zig` | done. Four typed source cases use the production path fixture and fault checker. A 202 response on a critical failure gives one warning and zero upstream fallback sites. The same status on an upstream failure gives one fallback site and no warnings. A guarded Result at 422 covers one site without diagnostics. A module initializer call at 2:24 sits on no generated path. It contributes no covered or fallback sites. All 3,962 baseline tests pass when the unseen call location is omitted. The isolated location test is the only added failure. All 32 original fault coverage tests remain. All 3,965 analyzer tests pass. The layering check passes. The mutation gate detects all 59 variants and exits 0 in 12,639 s. The empty-cache `verify.sh` run exits 0 in 1,246 s. | `9005cf61` |
| T3 `proof_ir.zig` | done. Four typed fixtures check Result classification, the complete ordered events, and the proof verdict. The guarded optional read derives a proof. A local alias and an object each emit an escape. An unguarded payload access emits a read. All three fail to derive a proof. The nested parser refusals report ZTS071 at 1:72 and 1:125. The conservative mutation changes the guarded read event to an escape at ordinal 0. All 3,965 baseline tests pass with that variant. The isolated guarded test adds the only failure. All 32 original test names remain. All 3,969 analyzer tests pass. The layering check passes. The mutation gate detects all 60 variants and exits 0 in 9,720 s. The empty-cache `verify.sh` run exits 0 in 1,183 s. | `81fd6222` |
| T3 `contract_builder.zig` | done. Seven typed fixtures check the serialized env, schema, egress, rate limit, and route fields through `extractContract`. The two POST routes prove `post_only`. The mixed table gives `post_only = false`. The literal key gives namespace `login-attempts` with `dynamic = false`. The computed key gives an empty namespace with `dynamic = true`. All 37 original tests remain, including the mixed-method guard and the literal serialization sweep. The mutation omits the third route when it is POST. All 3,969 baseline tests pass with that variant. With the isolated new mixed-route test, `post_only = false` still passes, then the count check finds two routes where it expects three. This is the only failure. All 3,976 analyzer tests pass. The layering check passes. The mutation gate detects all 61 variants and exits 0 in 11,594 s. The empty-cache `verify.sh` run exits 0 in 1,603 s. | `0fb3b8c4` |
| T3 `effect_inference.zig` | done. Three typed tests check named exported effects, declared callback capabilities, and file-import helper capsules. The discarded fetch result still gives `writes = true`, `read_only = false`, and `has_egress = true`. The clean helper and its local caller prove `read_only`. The network and crypto callbacks each discharge their declared capability. The file-import test checks read-only verdicts and the conservative full capability set. The mutation omits the egress flag for a discarded write result. All 3,976 baseline tests pass with that variant. The isolated fetch test is the only added failure, at the egress flag. Its write and read-only assertions pass. All 90 original effect inference tests remain, including the incomplete-effect, effect algebra, and bound cases. All 3,979 analyzer tests pass. The layering check passes. The mutation gate detects all 62 variants and exits 0 in 11,214 s. The empty-cache `verify.sh` run exits 0 in 1,005 s. | `6532c2bf` |
| T3 `flow_evidence.zig` | done. Three strict typed fixtures use the flow report and witness solver. The supported conjunction records both request predicates and the env presence predicate. It solves to `POST /leak`. The negative branch records the POST exclusion and env presence. The unsupported predicate retains the secret-flow refusal and produces no constructive request. The suite retains all 14 direct flow evidence tests and the solver decoder tests. The mutation resets the method when it reads a path constraint. All 3,979 baseline tests pass with that variant. The isolated conjunction fixture is the sole added failure. Candidate validation withholds the request because it violates the POST constraint. All 3,982 analyzer tests pass. The layering check passes. All 640 flow census probes match. The mutation gate detects all 63 variants and exits 0 in 11,904 s. The empty-cache `verify.sh` run exits 0 in 1,199 s. | `ab51a3fc` |
| T3 `proof_trace.zig` | done. Two strict typed fixtures check the serialized credential refusal. Both report `holds = false` with the full summary `credential data flows into response body`. The supported fixture publishes method POST, URL `/proof-fixture`, and `hasAuthHeader = true`. The unsupported predicate leaves the counterexample field absent. The suite retains all 19 direct proof trace tests, including the constructed branch, clock, and export cases. The mutation replaces the URL at publication with `/`. All 3,982 baseline tests pass with that variant. The isolated supported fixture adds the only failure at its exact URL assertion. All 3,984 analyzer tests pass. The layering check passes. The mutation gate detects all 64 variants and exits 0 in 11,343 s. The empty-cache `verify.sh` run exits 0 in 1,471 s. | `6f02f412` |
| T3 `property_diagnostics.zig` | done. The strict fixture checks one route-root Result diagnostic and one `result_unsafe` violation at 5:39. The guarded handler call produces a 401 path with the exact failed `jwtVerify` stub. The routed violation has no counterexample name, index, or stub source. The variant retains the routed stub source. The existing direct fixture fails at the source assertion. The added typed fixture also fails because it finds counterexample index 0. Both names are required by the mutation gate. The suite retains the independent JSONL, allocation, and positive `zttp:kv` cases. This result closes the 13 typed analyzer test units. All 3,985 analyzer tests pass. The layering check passes. The mutation gate detects all 65 variants and exits 0 in 11,777 s. The empty-cache `verify.sh` run exits 0 in 1,134 s. | this commit |
| S2a | done. Two captures at source revision `ab18d80c` match byte for byte. The golden records 814 commands over 267 tracked TypeScript inputs and four local CLI projects. Verified compile succeeds in 33 tracked cases where text check exits 1. The gate rejects a changed exit status, one changed contract byte, and a digest built from two real dependencies in reverse order. It also rejects a missing, empty, or incomplete record and an extra file beside the source. The canonical framing helper preserves the little-endian bytecode digests. Named gates and the empty-cache `verify.sh` run pass. | this commit |
| S2 merge | done. Build uses one analysis capability for compile and quiet CHECK. The two admission modes produce identical programs and module facts for the 110 direct handlers with a successful verified compile in the S2a golden. The census excludes 155 compile refusals, helper `examples/handler/utils.ts`, and graph `examples/handler/handler-with-imports.ts`. JSON check accepts 78 of the 110 handlers and refuses 32. The instrumented CLI reuses resolution in 107 cases. The three cases outside the shared path are `examples/routing/api-surface.ts`, `examples/routing/guard-flow.ts`, and `examples/routing/router.ts`. The stock CLI matches the baseline on all 110 cases, with 77 successful builds and 33 refusals. Exit statuses, output streams, file lists, and artifact payloads match. CHECK keeps its own verifier and flow results. The S2a golden matches byte for byte. The named gates exit 0. The mutation gate detects all 65 variants and exits 0 in 4,339 s. The empty-cache `verify.sh` run exits 0 in 1,646 s. | this commit |
| S3a | done. [Ten paired benchmark runs](#s3a-result) select the S3b design that stops emitting the specialized opcodes. All fixture checks pass. The empty-cache `verify.sh` run exits 0 in 1,140 s. | this commit |
| S3b | done. The precompile and codegen paths use generic emission for the eight numeric operations. The arithmetic control changes `sub_num` to `sub` and changes only the artifact SHA-256 in the contract. Both cached encodings return status 200 and body `"11"`. The old runtime table passes under the subtraction mutation. With the new test, the same mutation returns `"23"` and the named test detects it. All 71 bytecode identity rows and 814 CLI parity rows match, and the semantics hash matches. The required correctness suites pass. The mutation gate catches all 66 variants in 5,808 s. The empty-cache `verify.sh` run exits 0 in 1,641 s. The advisory `bench-check` still misses the stored `intArithmetic` threshold by 8.35% on the candidate and 9.80% on the parent. The immediate candidate retry misses on `jsonOps`. Ten alternating pairs after the full gates give candidate median throughput 0.75% above the parent on `intArithmetic` and 0.23% above it on `jsonOps`. The stored benchmark baseline retains its original bytes. | this commit |
| S4 proof card | done. The card prints plain `OK`, the reporting map is gone, and the four approved CLI fields match the comparison. The embedding controls, offline replay, clean-cache verifier, and full mutation gate pass. | this commit |
| S4 shared operations | done under S4-3 option 1. The two checkers share `typeof` comparison syntax and the Boolean checker uses the existing atom-name resolver. The named gates, clean-cache verifier, and all 66 mutation rows pass. | this commit |
| S7 | done. The shared lexical scan preserves diagnostics, CLI parity, and expert replay. The clean-cache verifier passes. The full mutation gate catches all 66 variants and matches the parent report. | this commit |
| F5 measurement | done. The inventory covers all 13 members. The `isFinite` pilot matches all 13 offline Expert cases. It also removes ZTS063 for a dependency's own binding. `verify.sh` passes on local main. The admission change led to Decision F5-2. | `d82084a7` |
| F5 registration removal | done. All 13 runtime registrations are absent. The 26 CLI control results match the baseline. Offline replay and empty-cache verification pass. | `a2b7e22d` |
| F5 | done. The owner chose A7 option 1. The legacy readers, saved-bytecode regression test, and production semantics hash stay. | this commit |
| V1 serve project context and schema paths | done. The smoke probes failed on the prior binary with a nested required-property diagnostic and a missing schema file. They pass with the repair. Implicit check, serve, dev from a subdirectory, and reload use the project that selected the handler. Explicit serve reports the nested requirement. With multiple handler paths, serve uses the project of the last path. SQLite resolves from the manifest directory and `--sqlite` takes precedence. Separate loopback requests return the exact rows from two SQLite databases. Reload continues to check and serve the startup database when the manifest path changes. The empty-cache verifier passed. | this commit |
| V1 inline serve imports | done. At `aaea86ad`, a typed relative import in `serve -e` failed with ZTS063, while the same file entry served HTTP 200. The check uses the prepared evaluation graph and the existing dependency reader. Smoke probes assert exact responses for file and inline imports. An invalid inline dependency reports its filename and the expected ZTS601, ZTS613, or ZTS629 code. The inline graph still refuses an unproved project requirement before pool creation. ZTS047 retains `<eval>:1:77`. A live loopback request to `serve -e` returned HTTP 200 with body `1`. The empty-cache verifier passed. | this commit |
| V1 serve diagnostics and template help | done. At `d535b24c` the controls reproduced repeated ZTS103 and ZTS628, an error-prefixed reload warning, a generic missing-file hint, and source flags in template help. Both serve fixtures now return the expected HTTP 200 body and one diagnostic with the correct label. Reload reports the new warning once. A missing file exits 1 and gives a recovery instruction. Runtime help lists the embedded handler options and the self-contained binary requirement for `attest`. Developer help, packaged help, and the two CHECK outputs match the parent byte for byte. The empty-cache verifier passed. | this commit |
| V1 Expert evidence publish guard | done. At `42d1c437`, a matching build filter let publication replace a sentinel in a private evidence file. The safe regression probe reported an empty selection instead of refusing the flags. The repaired task rejects both a matching filter and an empty filter before replay. The private record bytes match after both refusals. The unfiltered compare and offline publication each passed 1,112 tests with one skip and replayed all 13 cases. Publication recreated the absent private record byte for byte. The native gates, residual-guards gate, and empty-cache verifier passed. | `70530c97` |
| V1 Expert intent executable | done. At `71c5fcca`, the unfiltered private-prefix suite exited 1 with 16 failures and zero intent checks. With the build's installed executable, 1,112 tests passed and one live test skipped. The replay checked all 13 intent cases, with 11 successful outcomes. Repeating the compare used the cache. Changing the CLI with `-Dstrip=true` reran the compare with the same Expert test executable. The next stripped compare used the cache. Offline publication with a relative prefix and a custom executable directory recreated the private record byte for byte. The empty-cache verifier passed. | this commit |
| V1 Expert evidence read and report | done. At `2251f381`, a private checkout without `docs/evidence.json` made `zig build test-expert-app` exit 1 in the Zig cache check with `file_open FileNotFound` and no recovery instruction. The run now takes the record as an input only when the record exists, and the configure step repeats when a file appears in or leaves `docs/`. Without the record, the replay exits 1 and prints `zig build test-expert-app -Devidence-publish=true`. A stale record whose extra last line is `(end of file)` kept the old line diff running until a 240-second cap killed it. With the fix, the replay reports line 82 and exits 1 in 46 s. The restored record compares clean. The empty-cache verifier failed only at the parity golden, which needed rows for the two ZTS200 corpus cases of the next repair. The verifier then passed on the tree with this repair and the next two. | `20c026ce` |
| V1 ZTS200 escaped literal text | done. At `2251f381`, a ZTS200 message printed `type '?'` for a string literal type of 32 control bytes, in text and in JSON, while 31 bytes printed in full. A type longer than the message buffer now prints its escaped first bytes and `...`. Two corpus cases pin the boundary at 31 and 32 bytes, with ZTS200 at 3:5. The 32-byte case failed against the old printer with `type '?'`. The corpus floor is 236. The R7c census counts 189 cases with diagnostics and 179 help plans. The parity golden gains six rows for the two inputs, and no other row changed. The verifier passed on the tree with this repair, the previous one, and the next one. | `a2b1013e` |
| V1 repeated declaration lookup | done. `declaredParameterCount` in `type_names.zig` returns null only when no declaration has the name. The `declaresName` scan that followed could then never be true. The scan and its helper are gone. The type-arity controls and the analyzer suite pass. The verifier passed on the tree with this repair and the previous two. | `01c9f063` |
| V1 analyzer mutation timeout | done. At `01c9f063`, the runner passed its 900-second limit to `std.process.run`, which applies a timeout to each read and waits for exit with no limit. With a 300 ms limit, a child with periodic output and a child that closed its streams before it exited both ran past a 30-second cap. `runBounded` now spawns the child, reads under one deadline, and races the process wait against that deadline. At the limit it kills the child by its process id, reaps it, and returns `error.Timeout`. Three tests cover periodic output, closed streams, and a child that exits in time with its output and status. The two timeout tests check that the child process is gone. The runner kills only the direct child, as before, and not a process that the child started. The full analyzer mutation gate passed in 4,229 seconds: 59 of 59 analyzer rows, 3 of 3 precompile rows, and 4 of 4 runtime rows killed, with no survivors and no problems. The verifier passed. | `89c73be8` |
| V2 docs and decisions | done. A sweep found no current mention of a removed feature or step in `docs/decisions.md`, `CONCEPTS.md`, the AGENTS.md files, `README.md`, `docs/README.md`, `docs/user-guide.md`, or `docs/cli.md`. Dated plans and `advisor-plans/` keep their history, as the plan review accepted for Codex 7. The F1 website update is at website commit `05f01c1`. The website tree is clean at `d020138`, its sitemap `lastmod` of 2026-12-05 matches the last homepage change, and it names no removed feature. `deno task verify` passed in the website with 15 tests. No file needed a change. | this commit |

This table records the result of each completed unit. The [plan DAG](../plan_dag.md) gives the
status of the other units.
