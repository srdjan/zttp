# Plan: rederive the path analysis subsystem

Status: PA-1, PA-6, and Decision PA-B are done, 2026-12-25. The owner chose option (a) of
Decisions PA-A and PA-B and approved PA-1 on that day. PA-2 to PA-5 are proposals: the plan
authorizes no code change for them. The results are in section 10.

## 1. Summary

The subsystem reads the paths of a handler and answers two properties from them,
`fault_covered` and `authenticated`. It has three source files in `packages/zts/src`
(`path_generator.zig`, `auth_coverage.zig`, `fault_coverage.zig`) and one caller,
`packages/tools/src/precompile_check_run.zig`.

The largest gain is in the tests, not in the code. No committed mutant covers
`auth_coverage.zig`, the reader of the newest security property. Of 25 mutants that each
remove one of its guards, 10 fail a test and 15 pass. Five of the 15 accept an unsafe or
unproven handler.

The largest gain in the code is one type. `Constraint` stores each fact and its negation
as two variants. A prototype that stores the fact once, with a boolean, removes 58 of the
1401 branches of `path_generator.zig` and passes `zig build test-zts`.

The recommended order is PA-1 (tests), PA-2 (constraint type), PA-3 (one path pipeline),
PA-4 (typed causes), and PA-5 (loop bounds in their own file). PA-6 needs a decision.

## 2. Measurements

The baseline is commit `449a84e1`. Branches come from
`tooling/production_branch_metric.zig`. A test block does not count as a branch or a
function, but the line count includes it.

| File | Branches | Functions | Lines |
|---|---|---|---|
| `path_generator.zig` | 1401 | 182 | 7276 |
| `auth_coverage.zig` | 220 | 16 | 336 |
| `fault_coverage.zig` | 142 | 30 | 1989 |
| `counterexample.zig` | 86 | 16 | 1127 |
| `precompile_check_run.zig` | 353 | 27 | 1630 |

The 142 branches of `fault_coverage.zig` include its random handler generator, which only
the tests use.

The branches of `path_generator.zig` group as follows. The groups were measured at
`5b38c7d5`, where the file had 1437 branches, so read them as proportions.

| Group | Branches | Functions |
|---|---|---|
| Walk | 209 | 29 |
| Loop bounds | 159 | 19 |
| State, generation, and call scan | 132 | 32 |
| Constraint extraction | 110 | 9 |
| Call tracking | 97 | 12 |
| Solve and emit | 86 | 8 |
| Cost envelope | 54 | 8 |
| Stubs and trace output | 53 | 28 |
| Condition cases | 49 | 12 |

The largest functions are `runCheckOnParsedSource` (169 branches, 651 lines),
`trailingLimitValue` (42, 84), `walkPaths` (36, 143), `emitTestCase` (32, 116), and
`buildCostEnvelope` (32, 110).

In the 90 days before 2026-12-25, 57 commits changed `path_generator.zig`, and 34 of them
have a subject that names a fix. The counts are 29 and 18 for `fault_coverage.zig`, and 36
and 20 for `precompile_check_run.zig`.

Not measured: line and branch coverage, because the repository has no coverage tool for
Zig. The mutants in section 4 replace it for one file only.

## 3. Findings

### Type-driven findings

**PA-2. `Constraint` stores a fact and its negation as separate variants.** Four pairs
(`req_method` and `req_method_not`, `req_url` and `req_url_not`, `stub_truthy` and
`stub_falsy`, `result_ok` and `result_not_ok`) differ only in polarity. `status_is` holds
the same polarity in its field `expect`. Each reader then names both variants, and
`negateConstraint` exists only to map one to the other.

The prototype uses a union of five facts (`method`, `url`, `truthy`, `ok`, `status`) and a
field `holds`. It also reads a call behind a `const` in one place.

| | Before | Prototype |
|---|---|---|
| Branches of `path_generator.zig` | 1401 | 1343 |
| Lines of `path_generator.zig` | 7276 | 7141 |
| Lines changed in four files | | 194 added, 331 removed |
| `zig build test-zts` | passes | passes |

No other suite ran on the prototype. `counterexample.zig` has a second union with 13
variants and the same pairs, and a `TODO` to share one type. The prototype does not
include it, so the gain there is not measured.

**PA-4. The kind of a cause is read back from its message.** `faultCauseKind` and
`deterministicCauseKind` in `contract_types.zig` compare the start of a snippet with a
constant. A change of the message text can change the remedy that the user reads, and the
compiler cannot find it. The producers know the kind when they write the snippet. Put the
kind in `PropertyCause` as an enum and match on it. The owner of the snippet memory is
also split between three fields: `cause_snippet_owned`, `fault_cause_snippet_owned`, and
`owned_fault_cause_snippet`. `counterexample_pipeline.zig` in the runtime reads the kind from
the text too, so PA-4 changes it in the same unit.

### Mechanical findings

**PA-3. Two callers build the same path pipeline.** `analyzeHandlerPaths` builds the
import scan, the generator, the fault checker, the stamp, and the `authenticated` answer.
The check path and the graph compile call it. The single-module compile in
`precompile.zig` repeats the sequence, because it also reads the generator and the checker
later for the trace tests and the property violations. Its failure path builds a third,
shorter pipeline without the import scan. A step that one caller omits gives
two answers for one handler.

**PA-5. The loop bounds are a separate subject.** 19 functions and 159 branches find the
greatest number of runs of a loop, for example from a SQL `LIMIT`. They read the IR and
the `const` map, and nothing of the walk state. The probable new file is
`loop_bounds.zig`. The branch count does not change: the gain is a smaller file to read.

**PA-6. A handler with no final `return` has no walk limit.** `MAX_PATHS` counts emitted
paths, and such a handler emits none. The time of `zts check` doubles with each `if`: 0.15
s for 16, 0.57 s for 18, and 2.28 s for 20. The check then refuses the handler with
ZTS302, so the result is correct but late. The behavior is older than the
`authenticated` work.

**PA-7. `runCheckOnParsedSource` holds 169 branches in 651 lines.** It is the largest
function of the subsystem. No candidate was built, so this plan claims no gain. It needs
its own design.

## 4. Test findings

One test binary held 25 mutants of `auth_coverage.zig`, one for each guard. Each mutant ran
against the golden corpus (`zig build test-diagnostic-corpus`, 292 cases) and against the
six tests of `test-precompile` whose name holds `authenticat`. The other tests did not run
on the mutants.

| Result | Mutants |
|---|---|
| A corpus case fails | 9 |
| Only a precompile test fails | 1 |
| No test fails, and a probe handler shows the difference | 5 |
| No test fails, and the language already refuses the form | 2 |
| No test fails, and the cause is not known | 8 |

The five gaps are these. In each, the guard works today, and a change that removes it
passes the two checks:

1. A refusal with the status 399 is not a refusal.
2. A spread in the signed payload array, such as `[...parts, req.body ?? ""]`.
3. A payload array that does not contain the body.
4. A `join` separator that is not a literal.
5. A header name that is not a literal, in `req.headers.get(name)`.

The two forms that the language refuses are a call-site spread and a computed header name.

The eight unknown survivors are the guards for the module of a call, the route count, the
handler path count, the function value escape, the handler lower bound, the two labels of
the credential, and the request parameter. Probably another guard covers each one. A
mutant that removes both guards can confirm it.

`path_generator.zig` has two committed mutants, and `fault_coverage.zig` has none in its
own source. No survivor rate is measured for them.

## 5. Architecture findings

The layers are correct. `auth_coverage.zig` reads the generator through its public
functions, and the generator does not know the property. The contract takes its answer
from one place, `applyContractFacts`.

One boundary is weak: `PathGenerator` has public mutable fields (`facts`, `literals`,
`function_value_escape`, `handler_lower_bound`, `route_dispatch_count`) that readers use
in place of a function. Each reader must know which combination means "the paths are
complete". `auth_coverage.zig` and `faultAnalysisComplete` each write their own
combination. PA-1 comes first, because the unknown survivors are these guards.

## 6. Documents to update

- `docs/plan_dag.md`: one ring with the approved units. Only the lead edits it.
- `docs/plans/README.md`: the status row of this plan.
- `docs/solutions/`: no change is expected. The anchors into `path_generator.zig` name only
  the type `PathGenerator`, which stays. `zig build check-spine` confirms it.

No user document changes in PA-1 to PA-5, because no output changes.

## 7. Other items

The `verify` operation of the agent protocol does not read `requiredProperties`. For a
project that requires `authenticated`, and a handler that does not hold it, `check` gives
`"success":false` and `verify` gives `"success":true`. `verify` reports the grade of
`authenticated` as `analyzer_not_proved`. This is Decision PA-B.

The cases of a condition are built again on each visit. With 16 `if`s of 16 pairs each the
check takes 1.2 s. With 10 `if`s of 5 pairs it takes 0.05 s. A cache is not worth its
ownership rules at these numbers.

## 8. Units

Each unit ends with `zig build test` and `bash scripts/verify.sh`. The turn budget of each
unit is not measured.

| Unit | Change | Depends on | Check |
|---|---|---|---|
| PA-1 | Five corpus cases for the gaps, and a mutant row for each guard that a test covers. For each unknown survivor: a test, or the guard that covers it | - | `zig build test-diagnostic-corpus`, `zig build test-analyzer-mutants` |
| PA-2 | `Constraint` as a fact and `holds`, then the same type in `counterexample.zig` | PA-1 | `zig build test-zts`, and equal `zts check --json` output for each example and corpus file |
| PA-3 | The single-module compile takes its paths from `analyzeHandlerPaths`, which returns the generator and the checker to the callers that need them | PA-1 | `zig build test-precompile` |
| PA-4 | A kind in `PropertyCause`, and one owner for the snippet | PA-3 | `zig build test-zts`, `zig build test-precompile`, and equal suggestion text |
| PA-5 | Loop bounds in their own file | PA-2 | `zig build test-zts`, `zig build check-spine` |
| PA-6 | A limit on walk steps, if Decision PA-A selects it | PA-1 | A test with 40 `if`s and no `return` that ends |

Stop PA-2 if the branch count of `path_generator.zig` falls by fewer than 40, or if a
verdict changes. PA-4 can move a text that the recorded corpus pins. If the replay fails,
stop and report it, because a new recording needs the owner.

### Decisions of the owner

The owner chose option (a) of both decisions on 2026-12-25.

**Decision PA-A: the walk of a handler with no final `return`.**
(a) Add a limit on walk steps and report `truncated` (recommended). The output for a
handler that reaches the limit can change; ZTS302 stays.
(b) Run the path analysis only when the verifier found a `return` on each path. This
changes the order of the stages.
(c) Change nothing.

**Decision PA-B: the agent `verify` operation and `requiredProperties`.**
(a) `verify` fails when a required property is not proved, as `check` does (recommended).
(b) `verify` reports grades only, and its documentation says so.

## 9. Do not change

- The order of the guards in `refusal`. The first reason decides the text that the user
  reads.
- `countedSite`. The scan and the checker use it so that they count the same calls.
- `MAX_PATHS` and `MAX_CONDITION_CASES`. A higher value costs time, and a lower value
  refuses handlers that hold a property today.
- The fail-closed values: a missing import entry refuses, and an unread answer is false.
- The two quoted source lines of `path_generator.zig` in `analyzer_mutants.zon`, unless
  the same commit moves the row.

## 10. Progress

| Unit | Commit | Result |
|---|---|---|
| PA-B | `1c2b5229` | `verify` reads `requiredProperties`, as `check` does. The test gave `"success":true` before the change |
| PA-1 | `72d972e8` | Eight corpus cases, seven precompile tests, and eight mutant rows. No production code changed |
| PA-6 | `3968b87d` | The walk stops after 131072 condition cases. 40 and 120 `if`s with no `return` take 0.16 s |

PA-1 gave each unknown survivor of section 4 a cause.

| Guard | Cause |
|---|---|
| Module of a call | A new test. Without the guard, a check in an imported file makes a public key of the handler count as a secret |
| Handler path count | A new corpus case, `authenticated_unused_route_table` |
| Function value escape | A new corpus case, `authenticated_stored_function` |
| Request parameter | A new corpus case, `authenticated_callback_request` |
| Route count | The handler path count covers it |
| Label `user_input` | The guard for the request parameter covers it |
| Other labels | The guard for a write that the walk does not see covers it |
| Handler lower bound | No test. The only inputs found that need the guard are valid handlers, which it refuses |

The handler lower bound gave a false refusal. A handler that called `["a", "b"].map((t) => t)`
after a correct check did not hold `authenticated`, with the reason "a function value hides a
call from the analysis". Commit `62b3dddf` fixed this, and the corpus case
`authenticated_callback_result` covers it.

PA-6 found a second cause of the same delay. A `const` declaration whose `match` arms call a
module forks the walk, and `MAX_PATHS` did not stop it. The check of 18 such declarations took
1.88 s, and the check of 40 now takes 0.13 s. The largest count of condition cases in the
handlers of this repository is 48.
