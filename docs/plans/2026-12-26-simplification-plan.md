# Simplification plan: duplication, dependencies, modules

The owner asked on 2026-12-26 to simplify the codebase, reduce duplication, untangle
dependencies, and modularize. Four read-only reviews of `86ba729b` gave the findings. This file
holds the scope of each unit, its checks, and its result.

## Starting point

| Measurement at `86ba729b` | Value |
| --- | ---: |
| Production functions | 10,973 |
| Production branch points | 68,630 |
| Sum of cyclomatic complexity | 79,603 |
| Identical function bodies (30 tokens or more), redundant lines | 648 |
| Import cycles that production code uses | 12 groups, 92 files |

## Rules for every unit

- Behavior does not change. Diagnostic text, contract JSON, bytecode, prompt text, and the
  seeds in `packages/pi` keep their bytes. A defect found on the way gets a failing test first.
- A moved public name moves with its callers. No re-export stays behind, except in the root file
  of a package.
- No new row in `scripts/module-boundary.allow`.
- The new owner of a shared rule is a cohesive module, not a general helper file.
- Each unit is one or more commits on local `main`. Each commit passes `zig build test`.
  A unit that touches `packages/runtime` or the engine also passes `zig build test-zruntime`.
- A baseline binary from `86ba729b` and the new binary check the same tracked handlers. Their
  output must be equal, except for the defects of SM-1.

## Units

Wave A shortens the gates and fixes the two defects. Wave B deletes. Wave C moves and merges.
Wave D splits the long functions. Units of one wave change different files.

| Unit | Wave | Scope |
| --- | --- | --- |
| SM-1 | A | One checked reader for a string literal node (`IrView.getStringLiteral`). Two defects: a schema name or a record key that is not a literal read an unrelated string, and `normalize` refused a nested legacy `match` |
| SM-2 | A | The mutation, false-proof, and precision suites run once in `zig build test`, not seven times. `test-recorder-smoke` runs its own test only. Debug binaries capture no stack trace for each allocation |
| SM-3 | B | Dead code, unread state, and unread re-exports in `packages/zts` |
| SM-4 | B | The same in `packages/runtime`, `tools`, `pi`, `modules`, `zttp-sdk`, and `build` |
| SM-5 | C | Engine imports: `file_io` to `module_graph`, `helpers` to `http` and `trace`, `module_binding/types` to `resolver`, `interpreter/cmp` to `helpers`. One owner for the bytes of a string value and for the `Response` status |
| SM-6 | C | Compiler imports: the checkers do not import `diagnostic_projection`, `ResultShape` moves to `result_use.zig`, the annotation rule gets its own file. One owner for atom names, schema JSON, and lazy module facts |
| SM-7 | C | Runtime imports: the ten files around `handler_instance.zig` have no cycle |
| SM-8 | C | Expert: `expert_flags.zig`, one exchange for the two model clients, one digest rule, the edit diff leaves `repl.zig`, the journal is read once at open |
| SM-9 | C | One Git file source, one process helper, and one report for the gate executables |
| SM-10 | D | `precompile*.zig` have no cycle, and `runCheckOnParsedSource` and `compileResolvedHandler` become named stages |
| SM-11 | D | The legacy migration leaves `canonicalize.zig`, and the `.d.ts` output leaves `precompile_check.zig` |
| SM-12 | D | The contract JSON writer gets one function for each section, and the API schema comparison leaves `contract_diff.zig` |
| SM-13 | D | `runTurnBody`, `initFromEnvWithPreparedResume`, and `ui_payload.zig` become named stages |
| SM-14 | D | `validateAndLowerNominalConstructorsInternal` becomes four passes. The engine tests share one harness |
| SM-15 | D | The generational collector and the size-class heap, which no production code allocates from |

## Left out

- The honest cycles stay: the engine value types (9 files), the interpreter (7), the pi session
  (4), the server (3), the type syntax parser (3), and the type pool (2). Each is one subject in
  several files.
- The mirrors in `packages/proof-checker` stay (D-005), and `repair_validator.zig` stays an
  independent derivation.
- The performance findings that change a mechanism wait for the owner: the bytecode cache for a
  handler with imports, one compilation for each `zttp test` run, the access log, the shutdown
  poll, the prewarm lock, and the request body copies.

## Results

