# One owner for Result use and statement totality, 2026-12-19

Status: approved by the owner on 2026-12-19 (Decisions 4 to 6, option (a)).
A Fable and a Codex astra review come before the dispatch of U0. The plan
DAG ring is `RT`. This is next-steps Step 2, which the owner scheduled on
2026-12-18 (Decision 1 (a)).

## Findings

The lead checked the items marked "checked". The other items come from a
read-only map of the code and need the check named in their unit.

1. Result-use classification has two parser-IR walks with one shared core.
   `handler_verifier.zig` (ZTS303) and `proof_ir.zig` (`results_proved`) hold
   the same member classifier (`resultMemberKind` and `memberKind`, identical
   bodies), the same reference rule (`resultReference` and `referenceOf`,
   which differ only in the `results_active` gate of `proof_ir`), and the same
   guard rule (`resultGuard` and `guardEvent`). The coverage decision is not a
   copy: the verifier keeps a cover stack, and `proof_ir` derives coverage
   from events in `deriveResults`.
2. Two more Result member tables exist: `TypeChecker.verifierReportsAbsentRead`
   and `handler_verifier` `isErrorMember` and `isValueMember`.
3. Checked: the census in `packages/runtime/src/proof_ratchet.zig` counts a
   file that fails `certifyAt` as skipped and asserts nothing about the
   skips. The current run reports 123 files, 108 certified, and 15 skipped.
   A file that passes ZTS303 but has `results_proved = false` fails
   `certifyAt`, so such a disagreement is invisible. No test runs one source
   through both classifiers. Three parallel probe tables (in
   `handler_verifier.zig`, `proof_ir.zig`, and `proof_ratchet.zig`) use the
   same probe names.
4. Statement totality ("this statement always returns") has six parser-IR
   predicates: `functionAlwaysReturns`, `stmtReturns`, and `stmtReturnsQuick`
   in `handler_verifier.zig`; `branchAlwaysReturns` and `returnsOnEveryPath`
   in `type_checker.zig`; and `stmtAlwaysReturns` in `path_generator.zig`.
   `proof_ir.zig` folds totality again over the proof IR (`deriveTotality`
   and an inline fold in `deriveResults`). The proof-checker kernel keeps its
   own fold on purpose (D-005).
5. Checked: `TypeChecker.branchAlwaysReturns` reads only the last statement
   of a block and answers false for every `if`, with or without `else`. The
   other predicates accept a block when any statement always returns, and an
   `if` when both arms always return. The narrow rule answers false more
   often, which is the conservative direction: the probable effect is a false
   refusal after an early return inside an `if`/`else`, not a missed
   refusal. Unit U1 confirms it with a failing test first.
6. All five analyzer files are in the `zts-compiler` module. A new file there
   can serve all of them without an import cycle.

## Target

- One Result-use classifier that both walks call. The two walks stay, because
  one emits diagnostics and the other emits proof events.
- One parser-IR totality predicate with an exhaustive switch over `NodeTag`,
  so that a new tag is a compile error. `stmtReturns` stays as the ZTS302
  walk, because it also emits the ZTS304 warnings, but a census holds its
  `.always` answer equal to the shared predicate.
- One differential that runs each source through both classifiers, so the
  claim that ZTS303 and `results_proved` agree is checked, not stated.

## Units

The units run one at a time on local `main`. Each commit follows a passing
`bash scripts/verify.sh`. A unit that changes model-visible text waits for the
`D-W2` re-record window (D-012).

| Unit | Model | Budget | Needs | Work |
|---|---|---|---|---|
| U0 | Sonnet | 80 calls | none | Differential and named skips |
| U1 | Sonnet | 100 calls | U0 | One totality predicate |
| U2 | Sonnet | 120 calls | U0 | One Result-use classifier |

### U0: differential and named skips

- Files: `packages/runtime/src/proof_ratchet.zig`, the probe tables in
  `packages/zts/src/handler_verifier.zig` and `packages/zts/src/proof_ir.zig`.
- The census records the error of each skipped file. A table of named skips
  gives each row a path, the error, and the reason. An unnamed skip fails, and
  a row that no longer matches fails.
- One probe table replaces the three. Each probe source runs through the
  verifier (ZTS303 expected or not) and through `proof_ir` with the verifier
  off (`results_proved` expected or not). A disagreement fails unless a
  named-differences row gives its cause.
- Acceptance: `zig build test-proof-ratchet` and `zig build test-zts` pass
  unfiltered. The census prints its skip count, and every skip is named.
  Each disagreement found is reported to the lead before any fix.

### U1: one totality predicate

- Files: `packages/zts/src/parser/ir.zig` or a new `zts-compiler` file,
  `handler_verifier.zig`, `type_checker.zig`, `path_generator.zig`,
  `packages/tools/src/analyzer_mutants.zon`.
- First write a test that shows finding 5 as a false refusal, and confirm
  that it fails for that reason.
- Replace `functionAlwaysReturns` and its helpers, `stmtReturnsQuick`,
  `branchAlwaysReturns`, `returnsOnEveryPath`, and `stmtAlwaysReturns` with
  the one predicate.
- Add a census over the check corpus: `stmtReturns(...) == .always` equals the
  predicate, and the predicate equals lowering plus `deriveTotality` for each
  function body.
- Add analyzer mutant rows for the `if` arm and the block arm.
- Acceptance: the new test passes, `zig build test-analyzer-mutants` kills
  the new rows, and `verify.sh` passes. If `test-expert-app` replay changes,
  stop and report.

### U2: one Result-use classifier

- Files: a new `packages/zts/src/result_use.zig`, `handler_verifier.zig`,
  `proof_ir.zig`, `type_checker.zig`, `packages/tools/src/analyzer_mutants.zon`.
- Move the member classifier, the reference rule, the guard rule, and the
  binding collection to the new file. The 64-binding limit and the
  named-import gate stay in `proof_ir` as its refusal to classify.
- `verifierReportsAbsentRead`, `isErrorMember`, and `isValueMember` use the
  shared member classifier.
- No behavior change: the U0 differential, the ZTS303 tests, and the
  `proof_ir` tests must pass unchanged.
- Add analyzer mutant rows for the `.value` arm and the guard polarity.
- Acceptance: as U1.

## Open items outside this step

- `type_pool.addTypedResult` defines no `unwrap` field, but the classifiers
  treat `.unwrap` as a value read. No behavior is known to depend on it.
- `path_generator.extractResultOkConstraint` finds Result calls through its
  own `calleeMeta`, not `module_facts.resultCall`, so a guard on
  `requestJson(req).ok` does not fork generated tests. Decision 6 (a) defers
  it to next-steps Step 6.

## Owner decisions

The owner chose option (a) of each decision on 2026-12-19.

- Decision 4 (a): share the classifier rules only. The verifier walk and the
  `proof_ir` walk stay. Rejected: one walk with two outputs (b), and the
  differential with no code merge (c).
- Decision 5 (a): accept the stronger type-checker narrowing that one
  totality predicate gives. If `test-expert-app` replay changes, U1 waits for
  the `D-W2` re-record window (D-012). Rejected: keep the narrow rule as a
  separate predicate (b).
- Decision 6 (a): the `gen-tests` Result-guard gap goes to next-steps Step 6.
  Rejected: include it in Step 2 (b).
