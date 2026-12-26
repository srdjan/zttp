---
title: A manual gate floor fell behind deletions it did not run for
date: 2026-12-02
category: conventions
module: packages/tools (mutant runners)
problem_type: convention
component: testing_framework
severity: medium
applies_when:
  - "Deleting tests from test-cli, test-zruntime, or test-expert-app"
  - "Reading the result of zig build test-analyzer-mutants"
  - "Lowering or raising minimum_tests in a mutant table"
tags:
  - testing
  - gates
  - mutation-testing
  - floor
binds:
  - packages/tools/src/analyzer_mutants.zig
  - packages/tools/src/runtime_mutants.zon
---

# A manual gate floor fell behind deletions it did not run for

## Context

`zig build test-analyzer-mutants` runs three mutant tables in this order:

| Table | Steps | Floor (`minimum_tests`) |
|---|---|---|
| `packages/tools/src/analyzer_mutants.zon` | `test-zts` | 3800 |
| `packages/tools/src/precompile_mutants.zon` | `test-precompile` | 687 |
| `packages/tools/src/runtime_mutants.zon` | `test-cli`, `test-zruntime`, `test-expert-app` | 2250 (2300 before 2026-12-02) |

Each table first runs a floor build with no mutant. The floor fails when a test fails or when
fewer tests than `minimum_tests` pass. `scripts/verify.sh` does not run this step. A lead runs
it by hand.

On 2026-11-30 the runtime floor build passed 2,319 tests and skipped 4. Between that date and
2026-12-02, feature-removal units deleted tests from the three runtime steps. These units were
F2, F3b, F4a to F4d, and F1d1 to F1d4 of the foundation reset plan. No unit ran the mutant
step, and `verify.sh` passed for each unit. On 2026-12-02 the floor build passed 2,258 tests,
and the runtime table failed before its rows ran. The lead of unit T4-0 found the failure.
That lead had expected the step to run only the analyzer table, which passed.

## Guidance

When a unit deletes tests from `test-cli`, `test-zruntime`, or `test-expert-app`, run
`zig build test-analyzer-mutants` in the same unit. If the floor fails only on the count, set
`minimum_tests` in `runtime_mutants.zon` in the same commit. Write the measured count and the
date in the comment above it, and name the deletions in the commit message. The same rule
applies to `test-zts` and `analyzer_mutants.zon`.

Read the `totals:` line of every table and the floor line of every table. The first table's
pass does not show the result of the later tables. A floor failure ends the step before the
rows of that table run, so the log has no row results for that table.

A lower floor is a weaker gate. Lower it only for deletions that a unit made on purpose.
Do not lower it to hide a test that fails.

## Applicability

This applies to every manual gate that pins a count of tests from steps that other units
change. A check could hold this lesson: a floor-only run of the three tables inside
`verify.sh`. That check changes the cost of `verify.sh`, so the owner must decide it.
