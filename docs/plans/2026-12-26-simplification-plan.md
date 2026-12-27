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
  poll, the prewarm lock, and the request body copies. The last section gives their cost.

## Results

All 15 units are on local `main`. The measurements compare `86ba729b` with the last code commit
of the plan.

| Measurement | Before | After |
| --- | ---: | ---: |
| Production functions | 10,973 | 10,804 |
| Production branch points | 68,630 | 67,333 |
| Sum of cyclomatic complexity | 79,603 | 78,137 |
| Identical function bodies (30 tokens or more), redundant lines | 648 | 390 |
| Import cycles that production code uses | 12 groups, 92 files | 6 groups, 27 files |

| Unit | Last commit | Result |
| --- | --- | --- |
| SM-1 | `cd0c392d` | One checked reader for a string literal node. Both defects have a test that failed before the fix |
| SM-2 | `eddf98be` | Each of the three suites runs once |
| SM-3, SM-4 | `fde09c26`, `8dd920f5` | Dead code, unread state, and discarded parameters deleted |
| SM-5 | `83d26de9` | The engine import cycle went from 38 files to 9 |
| SM-6 | `c0d62383` | The checker cycle of 9 files is gone. `module_facts.LazyFacts`, `AtomTable.nameOf`, and `ir_json_literal` each own one rule. The intrinsic lowering has four passes |
| SM-7 | `43e13795` | The runtime cycle of 9 files is gone. `--watch` skips the directories that a tool writes |
| SM-8 | `25a5e944` | The two model clients share one exchange, and the journal is read once at open |
| SM-9 | `20588d7a` | The gates share one Git listing and one process helper |
| SM-10 | `f2e6ef91` | The precompile cycle of 5 files is gone. `runCheckOnParsedSource` went from 650 lines to 426, and `compileResolvedHandler` from 487 to 76 |
| SM-11 | `dbd6a044` | `canonicalize_legacy.zig` and `declaration_output.zig` |
| SM-12 | `6df93aa2` | One writer function for each contract section, and `api_schema_diff.zig` |
| SM-13 | `c5648508` | `runTurnBody` went from 490 lines to 62, and `initFromEnvWithPreparedResume` from 322 to 59 |
| SM-14 | `d9f6d8e0` | `Context` owns the closure upvalues, so the engine tests no longer set up a collector |
| SM-15 | `f034d0d8` | The collectors, the write barrier, and the size-class heap deleted: 2,862 lines |

Each unit passed `zig build test`, `zig build test-zruntime`, and `zig build test-proof-swallow`.
After each unit, 3,244 command outputs of the new binaries were equal to the output of the
binaries from `86ba729b`. Two read-only reviews of the full diff found one regression: an arena
for the upvalues hid single allocations from the lifetime guard. `d9f6d8e0` fixed it.

The in-process benchmarks ran 25 alternating rounds against the binary from `86ba729b`, with a
copy of that binary as the control. The mean change is 0.3 %. `intArithmetic` is 5 % slower
and `functionCalls` 2 %, and `httpHandlerHeavy` is 5 % faster. The control differs by up to 2 %.
No source change on the path of the first two explains the shift, so code layout is the probable
cause. A run with equal function alignment can confirm it. `zig build bench-check` fails for the
binary from `86ba729b` too: its recorded baseline comes from another commit and an older macOS.

Behavior differences that the reviews accepted:

- An import renamed to `toolInput`, such as `decodeForm as toolInput`, no longer adds an
  `application/json` request body to the contract. No `zttp:` module exports that name.
- A Debug build prints no allocation trace in a leak report (SM-2).
- A resumed expert session computes the protocol hash before it reads the metadata. When both
  fail, the session reports the hash error (SM-13).

Defects that are older than this plan. The owner approved the repair of each one on 2026-12-26,
after the plan closed:

- `-m` and `--memory` limited nothing. Repaired: the request arena holds at most that many
  bytes, and a refused allocation stops the handler with `500`.
- An import alias of `decodeQuery` or `decodeForm` was classified by its local name, so the
  contract listed its schema as a JSON request body. Repaired: the exported name decides.
- `req.headers.get("x-client-id")` added a second header parameter with the name `get`.
  Repaired: a method call on the headers adds only the header that it reads.

## Measurements of the performance findings

These numbers come from a ReleaseFast build of `81780680` on an 18-core macOS 27.3.0 host, and
no code changed. `hey` made the load. The large handler has 30 files and 5,250 lines. The one-file
handler holds the same code in one file. A server that holds no accepted proof recycles each
runtime after about 63 requests (`--lifecycle bounded`), and `--lifecycle ttl` shows the same
server without the recycle.

| Finding | Measured cost |
| --- | --- |
| No bytecode cache for a handler with imports | One rebuild takes 15.4 ms for the large handler, 2.3 ms for the one-file handler, and 0.1 ms for a 3-line handler. With 8 connections, `zttp serve` answers 4.5k requests per second with the recycle and 95.9k without it. A two-file, 8-line handler shows no loss. |
| One lock for all runtime rebuilds | With 8 connections, the one-file handler falls from 101.2k to 28.0k requests per second, and the deployed binary of the large handler from about 80k to 28k. 2.3 ms for each 63 requests gives a limit of 27k, so the lock explains the loss. The two prewarm threads save no time at start: the second runtime adds 15 ms for the large handler. |
| `zttp test` compiles the handler for each case | Each case after the first takes 0.09 ms for the 3-line handler, 6.7 ms for the one-file handler, and 13.1 ms for the large handler. |
| Request body copies | A 1 MiB body that the handler does not read costs 410 us of server CPU, and a GET costs 8 us. Copies take 44 % of the time, `read` 33 %, and `munmap` 15 %. Reading the headers again takes 1 %. |
| Access log | Each request costs 5 to 7 us more CPU. Throughput falls by 2 % to `/dev/null`, 8 % to a pipe, and 15 % to a file. The first review said 40 %, and this run does not confirm that number. |
| Shutdown poll | An idle server wakes 820 times per second and uses 0.45 % of one core. |

The first review also said that deployed binaries do not have the rebuild cost. They do: they load
bytecode, but the rebuilds wait for the same lock.

## The rebuild lock after the fix

Runtime builds now share a read-write lock, and only a reload takes it alone. The separate
compile lock is deleted, because the bytecode cache has its own lock. These numbers come from
ReleaseFast builds of `f6bf6140` (before) and of the fix (after) on the same host, with 8
connections. The large handler is a new one of 30 files and 5,253 lines, so its numbers do not
compare with the table above.

| Case | Before | After |
| --- | --- | --- |
| Deployed binary, 30 files | 17.1k requests per second | 49.6k |
| `zttp serve`, 30 files | 3.6k | 19.0k |
| `zttp serve`, the same code in one file | 16.6k | 46.5k |
| `zttp serve`, one line | 101.9k | 105.4k |

ThreadSanitizer reported no race in 24,803 parallel builds, and it did report a race that was
added on purpose. The one-file handler has no deployed number: `zttp compile` refuses it with
`TooManyFunctions`.

An older defect remains. With 8 busy connections, `zttp serve --watch` took more than 12 s to
serve a saved change, before and after the fix. An idle server took 0.2 s. Each request holds
`contract_lock` as a reader, and a waiting reload does not stop new readers.
The owner decided on 2026-12-27 to leave it. `--watch` is a development mode, and a fix would make
new requests wait for the slowest request in flight.

## The other follow-up changes

The contract lists the body of `decodeFormMultipart` as `multipart/form-data` (`f6bf6140`).
`HybridAllocator` is deleted, and `Context.request_arena` points at the arena (`5ac794f5`).

`benchmarks/perf-baseline.json` is recorded again at `5ac794f5` on macOS 27.3.0. In 151
interleaved rounds, that commit and the commit of the old baseline (`43f946a4`) have the same mean
speed: the difference is 0.1 %, and two copies of one binary differ by 0.2 %. `objectCreate` is
3.9 % slower than at `43f946a4`. The other 7 % of its miss in `bench-check` comes from the host.
