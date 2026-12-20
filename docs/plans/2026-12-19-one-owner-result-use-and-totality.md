# One owner for Result use and statement totality, 2026-12-19

Status: done on 2026-12-20 (U1a, U0, U1b, U2). Revision 2, after a Fable review and a Codex astra review. The owner
approved the design on 2026-12-19 (Decisions 4 to 6, option (a)). The plan
DAG ring is `RT`. This is next-steps Step 2, which the owner scheduled on
2026-12-18 (Decision 1 (a)).

## Findings

The lead checked the items marked "checked". The Codex astra review checked
each code citation against the source.

1. Result-use classification has two parser-IR walks with one shared core.
   `handler_verifier.zig` (ZTS303) and `proof_ir.zig` (`results_proved`) use
   the same member rule (`resultMemberKind` and `memberKind`; the text
   differs only in names), the same reference rule (`resultReference` and
   `referenceOf`, which differ only in the `results_active` gate of
   `proof_ir`), and the same guard rule (`resultGuard` and `guardEvent`). The
   coverage decision is not a copy: the verifier keeps a cover stack, and
   `proof_ir` derives coverage from events in `deriveResults`.
2. Two more Result member tables exist, and they separate members that the
   shared rule joins. `TypeChecker.verifierReportsAbsentRead` answers false
   for `.unwrap` and `.errors`. `isValueMember` excludes `unwrap`, and
   `isErrorMember` matches only `error`.
3. Checked: the census in `packages/runtime/src/proof_ratchet.zig` counts
   every `certifyAt` error as a skip, `OutOfMemory` included, and asserts
   nothing about skips. It also drops each file with no Result events. A run
   filtered to the census test reported 123 files, 108 certified, and 15
   skipped. The census compares one direction only: verifier safe but not
   re-derived. A file with unclassified evidence or unproved events fails
   `certifyAt` and is skipped unseen. A file with no Result events certifies.
4. Two single-case tests run one source through both classifiers: the
   65-binding test in `build_command.zig` and a guarded-source test in
   `proof_ratchet.zig`. No table does. Two probe tables (in
   `handler_verifier.zig` and `proof_ir.zig`) and one group of ratchet tests
   share 11 probe names.
5. The proof side has four verdicts: not classified, no events, proved, and
   unproved (`results_proved = hasResultEvents and deriveResults`). The
   verifier side has three: refused before the verifier runs, ZTS303, and
   clean. A boolean comparison of the two is wrong.
6. Statement totality ("this statement always returns") has six parser-IR
   predicates: `functionAlwaysReturns`, `stmtReturns`, and `stmtReturnsQuick`
   in `handler_verifier.zig`; `branchAlwaysReturns` and `returnsOnEveryPath`
   in `type_checker.zig`; and `stmtAlwaysReturns` in `path_generator.zig`.
   Five of them agree on statement tags. `proof_ir.zig` folds totality again
   over the proof IR, and the proof-checker kernel keeps its own fold on
   purpose (D-005).
7. Checked: `TypeChecker.branchAlwaysReturns` reads only the last statement
   of a block and answers false for every `if`. This causes a false ZTS309:
   `if (y === undefined) { if (c) { return 1; } else { return 2; } }` followed
   by `return y.length;` fails `zttp check`. The same code with one early
   `return` passes. The Fable review found no input where the stronger rule
   accepts a read that can still see `undefined`.
8. `functionAlwaysReturns` answers true for a bare expression body. The parser
   wraps an expression body in a `return`, so that answer is unreachable
   today. A shared predicate must answer false for every expression tag, or a
   later parser change can make it narrow after an `if` that does not return.
9. All five analyzer files are in the `zts-compiler` module. A new file there
   can serve all of them without an import cycle.

## Target

- One Result-use member, reference, guard, and binding rule that both walks
  call. The two walks and the two coverage decisions stay.
- One census over the verdict grid of the two classifiers, so that the claim
  that ZTS303 and `results_proved` agree is checked, not stated.
- One three-valued totality function. `stmtReturns` wraps it and emits the
  ZTS304 warnings. The other predicates call it.

## Units

The units run one at a time on local `main`. Each commit follows a passing
`bash scripts/verify.sh`, run in the foreground; each budget includes that
run. A unit that changes model-visible text waits for the `D-W2` re-record
window (D-012).

| Unit | Owner | Budget | Needs | Work |
|---|---|---|---|---|
| U1a | lead | 25 calls | none | Fix the false ZTS309 |
| U0 | Sonnet | 120 calls | none | Result verdict census |
| U1b | Sonnet | 100 calls | U1a | One totality function |
| U2 | Sonnet | 120 calls | U0 | One Result-use rule |

### U1a: fix the false ZTS309

- Files: `packages/zts/src/type_checker.zig`.
- First add the finding 7 source as a test that expects no diagnostic, and
  confirm that it fails with ZTS309.
- Then delete `branchAlwaysReturns` and call `returnsOnEveryPath` at its five
  call sites.
- Acceptance: the new test passes, `verify.sh` passes, and
  `test-expert-app` replay does not change. If replay changes, U1a waits for
  the `D-W2` window.

### U0: Result verdict census

- Files: `packages/runtime/src/proof_ratchet.zig`, where the existing
  census already compiles each corpus file through the production pipeline.
  If the census needs a new `zts` internal module, run
  `zig build test-module-boundary`.
- Define a verdict enum for each side, from finding 5. The census runs each
  input through the verifier and through `proof_ir` with the verifier off,
  and counts the inputs in each cell of the grid.
- Inputs: the files of the existing census roots, and a generated grid (the
  property-test exemption applies) over guard polarity (`ok`, `!ok`, none),
  `else` present or absent, then-arm returns or not, read kind (`value`,
  `error`), and read position (then arm, else arm, after the `if`, inside a
  closure, inside a loop).
- Assertions:
  - The cell "ZTS303 and proved" holds zero inputs. No row can excuse it.
  - Each input in the cell "clean and unproved" has a named row with its
    cause. An unnamed input fails, and a stale row fails.
  - Every cell is reached by at least one input, or has a row that states
    why no input can reach it.
  - The input count is at least the current corpus count plus the exact grid
    size.
- In the existing census, key each skip by its error, count per error, and
  name each skip with its path, error, and reason. An error that the table
  does not name, `OutOfMemory` included, fails.
- Keep the probe tables in `handler_verifier.zig` and `proof_ir.zig`. Their
  hand-written expected values are the only check that can find a wrong
  shared rule (Fable F7), and the analyzer mutant gate runs them. Keep the
  ratchet tests that exercise the kernel.
- Acceptance: `zig build test-zts` and `zig build test-proof-ratchet` pass
  unfiltered, and the census prints its count per cell. U0 reports each input
  in "ZTS303 and proved" or in an unexplained "clean and unproved" cell to the
  lead, and fixes none of them.

### U1b: one totality function

- Files: a new `zts-compiler` file or `packages/zts/src/parser/ir.zig`,
  `handler_verifier.zig`, `type_checker.zig`, `path_generator.zig`,
  `function_specs.zig`, `packages/tools/src/analyzer_mutants.zon`.
- Write one function that returns `always`, `never`, or `sometimes`, with an
  exhaustive switch over `NodeTag` and no `else` arm. Every expression tag
  answers `never` (finding 8).
- `stmtReturns` calls it and emits the ZTS304 warnings around it.
  `functionAlwaysReturns`, `stmtReturnsQuick`, `returnsOnEveryPath`, and
  `stmtAlwaysReturns` become calls that test for `always`, or are deleted.
- A test shows that the helper capsule `total` property does not change for
  the existing capsule tests.
- Add analyzer mutant rows for the `if` arm and the block arm.
- Acceptance: `zig build test-analyzer-mutants` kills the new rows, and
  `verify.sh` passes with no other test change.

### U2: one Result-use rule

- Files: a new `packages/zts/src/result_use.zig`, `handler_verifier.zig`,
  `proof_ir.zig`, `type_checker.zig`, `packages/tools/src/analyzer_mutants.zon`.
- The shared member rule returns the fine kind: `ok`, `value`, `unwrap`,
  `error`, `errors`, or `other`. The coarse kind of the two walks is a
  projection of it. `verifierReportsAbsentRead`, `isErrorMember`, and
  `isValueMember` read the fine kind, so their behavior does not change
  (finding 2).
- Move the reference rule, the guard rule, and the binding collection to the
  new file. The 64-binding limit and the named-import gate stay in
  `proof_ir` as its refusal to classify.
- Put the mutant rows on the atom arms. ZTS605 refuses a computed string key
  before either walk runs, so a mutant on that arm survives: record that
  reason in the mutant table.
- Acceptance: the U0 census counts, the ZTS303 tests, and the `proof_ir`
  tests do not change; `verify.sh` passes.

## Progress

| Unit | Result | Commit | Check |
|---|---|---|---|
| U1a | The false ZTS309 after an if/else that returns on both arms is fixed; a good corpus case failed before the fix | `34cb98f8` | `verify.sh` passed, expert replay unchanged |
| U0 | Census over 124 corpus files, 78 grid cases, and 5 witnesses: (ZTS303, proved) 0, (clean, unproved) 0; the 15 corpus skips are named by error | `ba117185` | `verify.sh` passed; lead rerun of `test-proof-ratchet` on an empty cache passed |
| U1b | Six totality predicates replaced by `IrView.returnStatus`; every expression tag answers `never`; a new block-arm test kills a mutant that survived before | `a5956872` | `verify.sh` passed; `test-analyzer-mutants` 61, 3, and 4 rows killed, 0 survived |
| U2 | `result_use.zig` owns the member, reference, guard, and declaration rules; both walks and `verifierReportsAbsentRead` call it; a new test kills the `unwrap` arm mutant | `655ea0ab` | `verify.sh` passed; `test-analyzer-mutants` 66, 3, and 4 rows killed, 0 survived; census lines identical, also in a lead rerun on an empty cache |

## Review record

- Fable F1, F2, F7: the differential became a census over a verdict grid
  with a generated input grid, over the corpus as well as probes. Accepted.
- Fable F3: the shared member rule returns the fine kind. Accepted.
- Fable F4: every expression tag answers `never`. Accepted.
- Fable F5: no fail-open in the stronger narrowing; the false ZTS309 is
  reproduced. Recorded as finding 7.
- Fable F6: the corpus census of totality against `deriveTotality` is
  dropped. It holds only for each function body and adds skip classes, and
  the kernel re-derives totality for each certificate. The behavior fix is
  its own unit, U1a. Accepted.
- Fable F8: U1 does not need U0; the census lives in `packages/zts`; budgets
  include `verify.sh`. Accepted.
- Codex astra: five claims were wrong or too broad, about identical text,
  certification of a file with no events, tests that run both classifiers,
  the number of probe tables, and generated tests for a `requestJson` guard.
  Findings 1, 3, 4, and the open items now state them correctly.

## Open items outside this step

- The census cannot tell ZTS303 from another verifier refusal on the module
  graph path, because that path returns no violation summary. A graph input
  that ZTS303 refuses but `proof_ir` proves would count as (other error,
  proved). No corpus input is such a case. Closing it needs the graph path to
  report the violation kind.
- The census names 15 skipped corpus paths, and 5 of them contain recording
  hashes. The `D-W2` re-record moves those paths, so it must update the rows.
- `type_pool.addTypedResult` defines no `unwrap` field, but the classifiers
  treat `.unwrap` as a value read. No behavior is known to depend on it.
- `path_generator.extractResultOkConstraint` finds Result calls through its
  own `calleeMeta`, not `module_facts.resultCall`, and needs an identifier
  receiver. A guard on `requestJson(req).ok` therefore gives no
  Result-specific constraint, although its returning branches can still
  give separate paths. Decision 6 (a) defers it to next-steps Step 6.

## Owner decisions

The owner chose option (a) of each decision on 2026-12-19.

- Decision 4 (a): share the classifier rules only. The verifier walk and the
  `proof_ir` walk stay. Rejected: one walk with two outputs (b), and the
  differential with no code merge (c).
- Decision 5 (a): accept the stronger type-checker narrowing that one
  totality predicate gives. If `test-expert-app` replay changes, the unit
  waits for the `D-W2` re-record window (D-012). Rejected: keep the narrow
  rule as a separate predicate (b).
- Decision 6 (a): the `gen-tests` Result-guard gap goes to next-steps Step 6.
  Rejected: include it in Step 2 (b).
