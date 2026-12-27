# ZTTP plan DAG

This file holds the dependency graph and live status of the active plan units, in the
`zed-dev-dag` format. The ZTTP rules for this file are in `.claude/skills/zttp-dev-dag/SKILL.md`.

Authority: approved by the owner on 2026-11-29. This file owns the status, dependencies, and
next action of each active plan unit. The plan files own the unit specifications and the result
records. Each row cites its plan unit by name.

Current wave: W2 (Wave 2 window, revision 2); SI-U6, W2-D3, W2-P9a1, W2-P11a, W2-P8a, W2-P8b, W2-P9a2, W2-P11b, W2-P11c, and W2-DOC done; the window is closed. Ring EH (one directory for the evaluation harness, Decision 32 (a)) is done: EH-E1 8094498f, EH-E2 f0591938, EH-E3 851cb3de. Ring PK (the agent files of `zttp init`) is done. Ring AU (the authentication property, with AU-6 to AU-9 of bet Decisions 21 to 24) is done in one re-record window (bet Decision 18 (a)): the owner recorded the corpus on 2026-12-25 (AU-REC). Bet Decisions 25 to 30 (a) added AU-10 to AU-15, which are done. AU-10, AU-11, and AU-13 change what the model sees, so the owner recorded again on the same day (AU-REC2), and the offline replay is green. Ring PA (the path analysis) is done for its approved units. No unit is active

## Status

### Foundation reset

- `FR-A0` is done at `526bd6e7`.
- `FR-T2` is done at `7716bf79`.
- `FR-T1a` is done at `278b4337`.
- `FR-T1b` is done at `0698a759`.
- `FR-T1c` is done at `cead8a02`.
- `FR-D1` is done at `c7a81212`.
- `FR-D1b` is done at `a4c94965`. The owner added it on 2026-11-30 (Decision 1 (a)).
- `FR-D2` is done at `eb5883ff`.
- `FR-C1` is done at `83d763d4`.
- `FR-S1` is done at `455c738a`.
- `FR-S5` is done at `ab2e5e5a`.
- `FR-F4` is done. The owner approved its start on 2026-11-30 (Decision 1 (a)). Its sub-units
  ran in the order F4a, F4b, F4c, F4d, with one commit each.
- `F4a` is done at `ecd61419`.
- `F4b` is done at `f7402434`.
- `F4c` is done at `3a7795a6`.
- `F4d` is done at `7b9480e9`.
- `FR-F2` is done at `db3c06d4`.
- `FR-F3` is done. The owner chose option (a) of Decisions F3-1 and F3-2 on
  2026-12-01. Its sub-units ran in the order F3a, F3b, with one commit each.
- `F3a` is done at `4113402b`.
- `F3b` is done at `75f87d48`.
- `FR-F1` is done. Its sub-units ran in the order F1a, F1b1, F1b2, F1c, F1d1, F1d2,
  F1d3, F1d4.
- `F1a` is done at `989cc43d`.
- `F1b1` is done at `0254ea68`.
- `F1b2` is done at `88ba708d`.
- `F1c` is done at `18df6ef1`.
- The F1d design, revision 2, is committed at `20dd0124`. The owner chose option (a) of
  Decisions F1d-1 to F1d-4 on 2026-12-01. Units F1d1 to F1d4 run in that order, with one
  commit each.
- `F1d1` is done at `802cb78f`.
- `F1d2` is done at `bcfe7ee1`.
- `F1d3` is done at `87da7212`.
- `F1d4` is done at `a987929e`. The website update is committed in `../ZTTP-WEBSITE` at
  `05f01c1`.
- `FR-F5` is the removal unit of Decision F1d-1 (a). The lead added it on 2026-12-01.
- `FR-T4` is done. All 16 frontend units passed their checks. The owner approved the scope on
  2026-12-02 in Decisions T4-1 to T4-3, T4-0-1, and T4-0-2.
- `T4a` is done. Its record is committed with `T4-0`.
- `T4-0` is done at `eb4d3c9e`.
- The owner chose option (a) of Decisions OT1 and OT2 on 2026-12-02. The floor of
  `runtime_mutants.zon` becomes 2,250 in its own commit, verified with `T4-1`. Unit `T4-0b`
  refuses ambient names as type parameters after `T4-1`.
- `T4-1` is done at `4e1ee2ab`. The floor commit is `fbf8c961`.
- `T4-0b` is done at `08e9ea0f`.
- `T4-2` is done at `b66d31ce`.
- The owner chose option (a) of Decision T4-2-1 on 2026-12-02. Unit `T4-7` deletes the
  whitespace trim of predicate headers after `T4-6`.
- `T4-3` is done at `c2cd3918` for four of its five STORE tests. Units `T4-3b` and `T4-3c` fix
  two defects that its probes found. The owner chose option (a) of Decisions T4-3-1 and T4-3-2
  on 2026-12-02. Unit `T4-3d` refuses the combined opener `<<` of an explicit call. After
  `FR-T4`, the lead proposes a restriction for the operand types of comparisons.
- `T4-3b` is done at `9f0af092`.
- `T4-3c` is done at `01ae395f`.
- `T4-3d` is done at `fbc804d7`.
- The owner chose option (a) of Decision T4-3d-1 on 2026-12-03. Unit `T4-3e` refuses a
  malformed type parameter list before `T4-4`.
- `T4-3e` is done at `442c0825`.
- The owner chose option (a) of Decision T4-3e-1 on 2026-12-03. Unit `T4-3f` refuses an
  empty generic list `<>` before `T4-4`.
- `T4-3f` is done at `e7f428d6`.
- The owner chose option (a) of Decision T4-3f-1 on 2026-12-03. Unit `T4-3f` also refuses an
  empty piece of a list, such as `B<number,>`.
- `T4-4` is done at `89f8101c`.
- The owner chose option (a) of Decisions T4-4-1, T4-4-2, and T4-4-3 on 2026-12-03. Unit
  `T4-4b` checks the type argument count at a type reference before `T4-5`. After `FR-T4`, the
  lead proposes a fix for string literal types longer than 255 bytes.
- `T4-4b` is done at `4ee6ab3f`.
- `T4-5` is done at `5c439402`.
- `T4-6` is done at `b991ab91`.
- `T4-7` is done at `bdbbca84`.
- `FR-T3a` is done. The plan records fixture measurements and the typed pilot.
- Fable and Codex Astra reviewed the `FR-T3` design. The plan records the corrections.
- `FR-T3` is done. The plan records the result for each typed analyzer test unit.
- `S2a` is done. The plan records the two matching CLI captures and the refusal probes.
- `FR-S2` is done. The plan records admission equivalence and public build parity.
- `FR-S3a` is done. Each workload fell short of the 5% specialization threshold.
- The plan records the `FR-S3b` design reviews and the legacy bytecode probe.
- `FR-S3b` is done. The compiler uses generic emission for the eight numeric
  operations and the runtime test verifies a cached specialized instruction.
- The plan records the `FR-S4` design, the measured diagnostic baseline,
  and the Fable and Astra reviews.
- The owner chose option (a) of S4-1 on 2026-12-13. The specialization count
  can leave the human proof card with the four matching CLI parity changes.
- The owner chose option (a) of S4-2 on 2026-12-13. The separate proof-card
  checkpoint is complete. The embedding controls passed. The lattice fold
  requires a design that preserves the embedding verdicts.
- `FR-S7` is done. The tokenizer and type syntax share the lexical byte rules.
  The named gates and the full mutation gate passed.
- The `FR-F5` measurement is complete. The `isFinite` pilot passed all 13 offline
  Expert cases. It also changed the diagnostic for a module that defines `isFinite`.
  The owner chose F5-2(a) to keep the name reservations.
- The 13 `FR-F5` registrations are removed. The runtime census and all 26 CLI
  controls passed. The owner chose A7 option 1 to keep the eight legacy numeric
  opcode readers and the current semantics hash. `FR-F5` is complete.
- The owner chose S4-3 option 1. `FR-S4` now shares the `typeof` comparison
  matcher and atom-name resolver while keeping both checker policies. The
  named gates, empty-cache verifier, and all 66 mutation rows passed.
- The [`FR-V1` review](plans/2026-11-28-foundation-reset-plan.md#v1-review-results)
  records nine repair units. The canonical verifier and both mutation gates
  passed for the review. The three serve repairs, the Expert evidence publish
  guard, the Expert intent executable, the Expert evidence read and report,
  the ZTS200 escaped literal text, the repeated declaration lookup, and the
  analyzer mutation timeout passed their probes and verifiers. `FR-V1` is
  done at `89c73be8`.
- `FR-V2` is done. Its sweep found no file to change.
- v0.28.0 is released from `ed7beedb` (published 2026-12-19). The first
  release run failed in the Linux gate, which runs as root: root can write a
  mode 0444 file. The owner chose to skip that read-only database test as
  root (`a956127c`). The advisory benchmark then missed, because F1d2 times
  its new load analysis inside each built-in benchmark. The owner chose to
  record a new baseline on a quiet host (Decision 3 (a), `ed7beedb`).
- Ring `RT` is next-steps Step 2: one owner for Result-use classification
  and statement totality. The owner approved its design on 2026-12-19
  (Decisions 4 to 6, option (a)). Revision 2 applies a Fable review and a
  Codex astra review. `RT-U1a` fixed a reproduced false ZTS309 at `34cb98f8`.
  `RT-U1b` replaced six totality predicates with one function at `a5956872`.
  `RT-U2` moved the shared Result-use rules into `result_use.zig` at `655ea0ab`.
- Ring `OF` is next-steps Step 3: one owner per analyzer fact. The owner approved
  Decisions 8 to 11 (option (a)) on 2026-12-20. Review found that a route key
  covered by an earlier key, or a duplicate key, gives a contract that claims
  `requiresBearer` for a route that the runtime serves without it. U1 and U2
  close that.
  The owner chose an early re-record window for U1, U2, and U4 (Decision 12
  (a)), because the restriction and policy hashes are model-visible. U1 is
  done at `4b3477a4`, U2 at `47577983`, U3 at `ea2734e6`, and U4 at `93cd6ec1`. The owner
  re-recorded the replay (`OF-RR`, Decision 13 (a)) at `4c4d4f80` and `864dbb74`, and
  `f950e9e2` moved the proof-ratchet skip rows to the new generations. U5 is done at
  `538b4250`. Ring `OF` is complete.
- Ring `SI` is next-steps Step 4: the check and the runtime read the same
  inputs. It takes over U3 of the 2026-12-05 improvements plan. The owner
  approved revision 2, after a Fable review and a Codex astra review, on
  2026-12-21 (Decisions 14 to 16, option (a)). U1 is done at `019df0d8`, U2 at
  `44c69f52`, U3 at `77f0cf93`, U4 at `154439d1`, and U5 at `76e58703`. The
  Wave 2 research found that `edit_simulate` still omits `requiredProperties`,
  so the [Wave 2 window plan](plans/2026-12-21-wave-2-window.md) reopens the
  ring with U6. U6 is done at `a05a396a`.
- Ring `W2` is the Wave 2 window, revision 2 of
  [its plan](plans/2026-12-21-wave-2-window.md), after a Fable review and a
  Codex astra review. It replaces `P8`, `P9`, and `P11` of the 2026-11-29
  plan. The owner chose Decision 17 (a) (revise the specs before dispatch) and
  approved Decisions 18 to 22 and then 23 to 27 (option (a)) on 2026-12-21.
  Decision 23 replaces Decision 22. The green units run
  first. The replay was red by plan from `W2-P8b` until the owner re-recorded
  in `W2-P11c`, which is done at `b38a254d`. The owner chose Decision 30 (a)
  for `W2-DOC` on 2026-12-22: the website "Measured" card states the v0.28.0
  record. `W2-DOC` is done at `68c35fbf` (changelog) and `1f0175f` in
  `../ZTTP-WEBSITE`. The window is closed; `W2-P9` and `W2-P10` stay deferred.
- Ring `EH` is next-steps Decision 4: one directory for the evaluation harness,
  [its plan](plans/2026-12-22-eval-harness-directory.md). The owner chose
  Decision 32 (a) on 2026-12-22: the harness moves into `packages/pi/src/eval/`
  and a test keeps shipped pi code out of it, not into a separate package.
  E1 is done at `8094498f`, E2 at `f0591938`, and E3 at `851cb3de`. Ring `EH` is
  complete.
- The plan runs one unit at a time on local main, so the ready set of this graph is wider
  than the next unit.

- Ring `PK` is the packaging plan of BET-2 in
  `docs/plans/2026-12-25-agent-packaging-plan.md`. The owner chose option (a) of bet
  Decisions 13 and 14 on 2026-12-25. `PK-1`, `PK-3`, and `PK-2` ran in that order.
  `PK-1` is done at `80a8d22f`. The results of `PK-3` are in the Progress section of the plan.
- Ring `AU` is the authentication design of BET-1 in
  `docs/plans/2026-12-25-authentication-property-design.md`. The owner chose option (a) of bet
  Decisions 7 to 12, 18, and 20 on 2026-12-25. Decision 18 opened one re-record window for
  the property, for `AU-1`, and for a correction of the `weather-egress` corpus case.
  The build split `AU-2` in three parts and added `AU-5` (Decision 20). Option (a) of
  Decisions 21 to 24 added `AU-6` to `AU-9`. `AU-1` to `AU-9`
  are done. `AU-REC` is done: the owner recorded all 18 cases on 2026-12-25. The record has 10
  first drafts that pass (13 before), 16 cases that reach green (17 before), and 16 that pass
  their intent (17 before). One of the 16, `credential-near-header`, refuses each valid token
  in a real run, and its intent test does not see that. Option (a) of bet Decisions 25 to 27
  on 2026-12-25 added `AU-10` to `AU-12` for the causes, and they are done. `AU-10` accepts a
  component function as the first argument of `h` too, because the runtime renders one.
  Option (a) of bet Decisions 28 to 30 on the same day added `AU-13` to `AU-15`, and they
  are done. For `AU-14`, the recorder skips each `replay_pure` call, and the replay runs it.
  `AU-REC2` is done: the owner recorded all 18 cases again on 2026-12-25. The record has 10
  first drafts that pass, 17 cases that reach green, and 17 that pass their intent (16 and 16
  in `AU-REC`). `credential-near-header` now accepts a valid token in a real run.
- Ring `PA` is the path analysis plan in
  `docs/plans/2026-12-25-path-analysis-rederivation.md`. The owner chose option (a) of
  Decisions PA-A and PA-B on 2026-12-25 and approved `PA-1`. `PA-B` is done at `1c2b5229`,
  `PA-1` at `72d972e8`, and `PA-6` at `3968b87d`. PA-2 to PA-5 are proposals without
  approval, so this graph does not hold them.
- Ring `FE` is the request boundary plan in
  `docs/plans/2026-12-27-request-boundary-plan.md`. The owner approved all five units on
  2026-12-27, in the order `FE-R1`, `FE-R3`, `FE-R2a`, `FE-R2b`, `FE-R2c`. `FE-R2b` is done
  at `33d3f10c`, `FE-R1` at `c9320937`, `FE-R3` at `028319eb`, and `FE-R2c` at `42270281`.
  Fable and Codex Astra reviewed the four commits. Their findings are corrected at `0cf55c10`,
  `839238d7`, and `a5bcba09`.
- `FE-R2a` is written and not committed. The replay of the recorded case `jwt-auth` fails with
  it, because the check now accepts an earlier draft of that conversation. Next action, by the
  owner: record the corpus again (D-012). The lead then publishes the evidence and commits.

### Queued

- `W2-P9` (batch fills and skeletons) and `W2-P10` wait for evidence
  (Decisions 2 (a) and 19 (a)). `W2-P10` waits until `zttp ledger stats` shows a
  recurring `model_retry` code. A two-hole record case waits for a recorder
  that records a second user turn (Decision 24 (a)).
- Wave 3 is the deferred backlog. The owner approved `W3-SCALE` as deferred backlog on
  2026-11-29. No plan schedules it.

### Audit findings

- A1 (applied 2026-11-29 by owner approval): `FR-S2` needs `FR-T1c`. `FR-T1c` gives the exact
  oracle for the refusal in `build_command.zig`, and `FR-S2` rewrites `runBuild`.
- A2 (applied 2026-11-29 by owner approval): `FR-S2` needs `FR-S1`. `FR-S1` changes contract
  and bytecode bytes, and the S2a baseline records them.
- A3 (derived edge): `FR-F1/F1c` needs `F1a` and `F1b2`, from the plan words "the remaining
  fixtures of M1".
- A4 (shared files): `F4a` and `F4b` edit the `zts_cli.zig` registry. `F4b` and `F4c` edit
  `cli_help.zig`. They cannot run in parallel.
- A5 (applied 2026-12-01 by owner approval, Decision F5-1 (a)): `FR-V1` needs `FR-F5`, because
  V1 reviews the combined diff of the reset.
- A6 (recorded 2026-12-08): `FR-T3` uses the committed mutation runner from `FR-T2`.
  `FR-T2` is already done. The proposed dependency edge awaits owner approval.
- A7 (resolved by owner option 1). The proposed opcode retirement depended on
  `FR-S3b`. The owner retained the legacy readers and the semantics hash for
  the Foundation reset. `FR-F5` closes on its existing prerequisite.
- A8 (applied 2026-12-18 by owner approval): next-steps Decision 2 (a) holds
  `W2-P10`, so `W2-P11` needs `W2-P8` and `W2-P9`, not `W2-P10`.
- A9 (applied 2026-12-21 by owner approval, Decision 26 (a)): `W2-P9a2` needs
  `W2-P9a1`, because both can edit `contract_builder.zig`. `W2-D3` needs
  `SI-U6`, because both touch `edit_simulate.zig` (W2-D3 edits a comment that
  names the deleted tool).
- A10 (applied 2026-12-27): the lead removed the edge from `FE-R2c` to `FE-R2a`. The owner let
  the lead choose the order of the units. `FE-R2c` needs only a guard for one name, and that
  guard worked before `FE-R2a`. Its replay passed without a new recording.

## Rings

| Ring | Title |
|---|---|
| FR | Foundation reset, revision 2, approved 2026-11-28 |
| W2 | Wave 2 window: headers, typed holes, and the corpus, revision 2, approved 2026-12-21 |
| W3 | Post-reset Wave 3: tracked backlog, not scheduled |
| RT | One owner for Result use and statement totality, approved 2026-12-19 |
| OF | One owner per analyzer fact (next-steps Step 3), approved 2026-12-20 |
| SI | Check and run read the same inputs (next-steps Step 4), approved 2026-12-21 |
| EH | One directory for the evaluation harness (next-steps Decision 4), approved 2026-12-22 |
| PK | The agent files of `zttp init` (BET-2), approved 2026-12-25 |
| AU | The authentication property (BET-1), design accepted 2026-12-25 |
| PA | The path analysis: missing tests and a walk limit, approved 2026-12-25 |
| FE | Values that cross the request boundary: returns, deploy verdict, request input, approved 2026-12-27 |

## Items by level

| Level | Id | Title | Size | Hard | Needs | Files |
|---|---|---|---|---|---|---|
| 0 | FR-A0 | Done: A0 baseline | 10 calls | no | none | `docs/plans/2026-11-28-foundation-reset-plan.md` |
| 1 | FR-T2 | Done: T2 committed mutants for the analyzers | 70 calls | no | FR-A0 | `packages/tools/src/analyzer_mutants.zig`, `packages/tools/src/analyzer_mutants.zon`, `build/proof_gates.zig`, `agents.json` |
| 2 | FR-T1a | Done: T1a exact oracles in packages/zts | 80 calls | no | FR-T2 | `packages/zts/src/pipeline_tests.zig`, `packages/zts/src/parser/root.zig`, `packages/zts/src/parser/parse.zig`, `packages/zts/src/http.zig`, `packages/zts/src/bool_checker.zig`, `packages/zts/src/type_checker.zig` |
| 2 | FR-T1b | Done: T1b exact oracles in the precompile check tests | 50 calls | no | FR-T2 | `packages/tools/src/precompile_check_tests.zig` |
| 2 | FR-T1c | Done: T1c exact oracles in runtime and pi | 40 calls | no | FR-T2 | `packages/runtime/src/build_command.zig`, `packages/runtime/src/runtime_http.zig`, `packages/pi/src/test_support/lockdown.zig` |
| 2 | FR-D1 | Done: D1 literals inside types | 60 calls | no | FR-T2 | `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/type_syntax_lowering.zig`, `packages/zts/src/parser/type_syntax_scan.zig`, `packages/zts/src/type_pool.zig`, `tests/corpus/` |
| 3 | FR-D1b | Done: D1b literals inside template types | 50 calls | no | FR-D1 | `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/type_syntax_lowering.zig`, `packages/zts/src/type_pool.zig`, `tests/corpus/` |
| 0 | FR-D2 | Done: D2 argument collector leak | 25 calls | no | none | `packages/tools/src/zts_cli.zig`, `packages/tools/src/precompile_args.zig` |
| 0 | FR-C1 | Done: C1 unreferenced declarations | 20 calls | no | none | `packages/runtime/src/self_extract.zig`, `packages/tools/src/precompile_graph_check.zig`, `packages/runtime/src/handler_instance.zig`, `packages/zts/src/parser/parse.zig`, `scripts/manual-scripts.allow` |
| 3 | FR-S1 | Done: S1 remove the AOT fast path | 80 calls | no | FR-T1a | `packages/zts/src/handler_analyzer.zig`, `packages/zts/src/bytecode.zig`, `packages/zts/src/bytecode_cache.zig`, `packages/zts/src/contract_types.zig`, `packages/runtime/src/self_extract.zig`, `packages/tools/src/bytecode_identity_golden.txt` |
| 2 | FR-S5 | Done: S5 one Result classifier | 60 calls | no | FR-T2 | `packages/zts/src/module_facts.zig`, `packages/zts/src/bool_checker.zig`, `packages/zts/src/handler_verifier.zig`, `packages/zts/src/proof_ir.zig` |
| 0 | FR-F4 | Done: F4 CLI feature removals | 160 calls | no | none | `docs/cli.md`, `CHANGELOG.md` |
| 0 | FR-F2 | Done: F2 scripted model client | 90 calls | no | none | `packages/pi/src/eval/standin/`, `packages/pi/src/loop.zig`, `packages/pi/AGENTS.md`, `build/tooling.zig`, `build.zig` |
| 1 | FR-F3 | Done: F3 one evidence record | 160 calls | yes | FR-F2 | `packages/pi/src/eval/expert_codegen_record.zig`, `packages/pi/src/eval/expert_evidence_identity.zig`, `docs/evidence.json`, `build/host_tests.zig`, `build/tooling.zig`, `tooling/release_check.zig` |
| 0 | FR-F1 | Done: F1 zttp serve refuses what zttp check refuses | 360 calls | yes | none | `packages/runtime/src/`, `scripts/`, `docs/decisions.md` |
| 1 | FR-F5 | Done: F5 remove 13 refused runtime registrations | measure | no | FR-F1 | `packages/zts/src/builtin_results.zig`, `packages/zts/src/known_globals.zig`, `packages/runtime/src/handler_instance.zig`, `packages/runtime/src/runtime_http.zig`, `packages/runtime/src/zruntime_tests.zig`, `packages/runtime/src/legacy_sub_num_fixture.zig` |
| 2 | FR-T4 | Done: T4 frontend tests assert verdicts | 400 calls | no | FR-T2 | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `tests/corpus/` |
| 1 | FR-T3a | Done: T3a fixture typing and count | measure | no | FR-F1 | `docs/plans/2026-11-28-foundation-reset-plan.md` |
| 2 | FR-T3 | Done: T3 analyzer tests through the production analysis | design | yes | FR-T3a | `packages/zts/src/`, `packages/tools/src/analyzer_mutants.zon` |
| 4 | FR-S2 | Done: S2 one driver for check and compile | design | yes | FR-T1b, FR-T1c, FR-S1, FR-F1 | `packages/tools/src/precompile.zig`, `packages/tools/src/precompile_check_run.zig`, `packages/tools/src/precompile_graph_check.zig`, `packages/runtime/src/build_command.zig` |
| 1 | FR-S3a | Done: S3a specialization measurement | measure | no | FR-F1 | `docs/plans/2026-11-28-foundation-reset-plan.md` |
| 5 | FR-S3b | Done: S3b generic numeric emission | design | yes | FR-S3a, FR-S2 | `packages/tools/src/precompile.zig`, `packages/zts/src/parser/codegen.zig`, `packages/zts/src/node_types.zig`, `packages/zts/src/bool_checker.zig`, `packages/runtime/src/zruntime_tests.zig`, `packages/runtime/src/legacy_sub_num_fixture.zig`, `packages/tools/src/runtime_mutants.zon`, `docs/performance.md`, `docs/typescript.md`, `CHANGELOG.md` |
| 6 | FR-S4 | Done: S4 share the typeof matcher and atom-name resolver | design | yes | FR-T3, FR-S3b | `packages/zts/src/parser/ir.zig`, `packages/zts/src/type_checker.zig`, `packages/zts/src/bool_checker.zig`, `packages/zts/src/module_facts.zig`, `docs/internals/architecture.md` |
| 3 | FR-S7 | Done: S7 one copy of each lexical rule | 60 calls | no | FR-D1, FR-T4 | `packages/tools/src/analyzer_mutants.zon`, `packages/zts/src/parser/lexical.zig`, `packages/zts/src/parser/tokenizer.zig`, `packages/zts/src/parser/type_syntax.zig`, `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/parser/type_syntax_scan.zig`, `packages/zts/src/parser/type_syntax_store.zig`, `scripts/zts-tiers.allow` |
| 7 | FR-V1 | Done: V1 adversarial review and nine repairs | review | no | FR-D2, FR-C1, FR-S5, FR-F4, FR-F3, FR-S4, FR-S7, FR-F5 | `docs/plans/2026-11-28-foundation-reset-plan.md` |
| 8 | FR-V2 | Done: V2 docs and decisions | docs | no | FR-V1 | `docs/decisions.md`, `CONCEPTS.md`, `AGENTS.md`, `../ZTTP-WEBSITE/` |
| 0 | SI-U6 | Done: U6 edit_simulate uses the check settings | 60 calls | no | none | `packages/tools/src/edit_simulate.zig`, `packages/tools/src/check_context.zig` |
| 1 | W2-D3 | Done: D3 delete the two REPL-only tools | 40 calls | no | SI-U6 | `packages/pi/src/tools/zts_expert_ast_rewrite.zig`, `packages/pi/src/tools/gen_tests.zig`, `packages/pi/src/tool_registry.zig`, `packages/pi/src/tools/repair_apply.zig` |
| 0 | W2-P8a | Done: P8a one reserved-header predicate; the server drops reserved handler headers | 60 calls | no | none | `packages/zts/src/http.zig`, `packages/runtime/src/server_response.zig`, `packages/runtime/src/proof_adapter.zig` |
| 0 | W2-P9a1 | Done: P9a1 the veto and the build refuse holes | 80 calls | no | none | `packages/pi/src/aggregate_proof.zig`, `packages/runtime/src/build_command.zig`, `packages/zts/src/contract_builder.zig` |
| 0 | W2-P11a | Done: P11a the corpus case list | design | yes | none | `docs/plans/2026-12-21-wave-2-window.md`, `docs/plans/2026-12-21-wave-2-corpus-cases.md` |
| 1 | W2-P8b | Done: P8b Response init headers in the checker, flow, and runtime | 200 calls | no | W2-P8a, W2-P11a | `packages/zts/src/type_checker.zig`, `packages/zts/src/flow_interp.zig`, `packages/zts/src/flow_checker.zig`, `packages/zts/src/http.zig`, `packages/runtime/src/runtime_http.zig`, `docs/ts-restrictions.md` |
| 2 | W2-P9a2 | Done: P9a2 hole frames report the type of their position | 60 calls | no | W2-P8b, W2-P9a1 | `packages/zts/src/contract_builder.zig`, `packages/tools/src/precompile_check_tests.zig` |
| 3 | W2-P9 | Deferred: P9b batch fills and P9c skeletons wait for a recorded cost | L | no | W2-P9a2 | `packages/pi/src/tools/zts_expert_fill_hole.zig`, `packages/pi/src/expert_workflow.zig` |
| 3 | W2-P11b | Done: P11b the corpus cases | 80 calls | no | W2-P9a2 | `packages/pi/src/eval/expert_codegen_record.zig`, `packages/pi/src/eval/standin/hole_seeds.zig` |
| 4 | W2-P11c | Done: P11c owner re-record and evidence publish | measure | no | W2-P11b | `docs/evidence.json` |
| 5 | W2-DOC | Done: DOC website and changelog | docs | no | W2-P11c | `CHANGELOG.md`, `../ZTTP-WEBSITE/` |
| 0 | EH-E1 | Done: E1 move the harness into src/eval/ | 120 calls | no | none | `packages/pi/src/eval/simulator/`, `packages/pi/src/eval/standin/`, `packages/pi/src/eval/expert_codegen_record.zig`, `packages/runtime/src/proof_ratchet.zig`, `build/host_tests.zig` |
| 1 | EH-E2 | Done: E2 the eval boundary test | 40 calls | no | EH-E1 | `packages/pi/src/tests.zig`, `packages/pi/AGENTS.md` |
| 0 | EH-E3 | Done: E3 two cleanups from the W2 reviews | 15 calls | no | none | `packages/zts/src/contract_builder.zig`, `packages/pi/src/tools/zts_expert_holes.zig` |
| 0 | PK-1 | Done: PK-1 write the three files | S | no | none | `packages/runtime/src/init_command.zig`, `scripts/smoke-v1.sh` |
| 1 | PK-3 | Done: PK-3 measure the shipped files | measure | no | PK-1 | `docs/plans/2026-12-25-agent-packaging-plan.md` |
| 2 | PK-2 | Done: PK-2 documentation | docs | no | PK-3 | `README.md`, `docs/user-guide.md`, `docs/cli.md`, `STRATEGY.md`, `CHANGELOG.md`, `../ZTTP-WEBSITE/` |
| 0 | AU-1 | Done: AU-1 tie a call only to a const name | S | no | none | `packages/zts/src/path_generator.zig`, `packages/pi/src/tools/common.zig`, `tests/corpus/` |
| 1 | AU-2a | Done: AU-2a read the status of a same-file response helper | design | yes | AU-1 | `packages/zts/src/path_generator.zig`, `tests/corpus/` |
| 0 | AU-2b | Done: AU-2b verifier metadata and the calls that may come before a check | design | yes | none | `packages/zts/src/module_binding/types.zig`, `packages/zttp-sdk/src/binding.zig`, `packages/modules/src/security/auth.zig` |
| 2 | AU-2c | Done: AU-2c the reader of the paths | design | yes | AU-2a, AU-2b | `packages/zts/src/auth_coverage.zig`, `tests/corpus/` |
| 3 | AU-3 | Done: AU-3 trust a verifier call only with correct arguments | design | yes | AU-2c | `packages/zts/src/auth_coverage.zig`, `packages/zts/src/flow_interp.zig`, `packages/tools/tests/fixtures/flow_precision/auth/auth_webhook_logged.ts` |
| 4 | AU-4 | Done: AU-4 property name, help text, contract field, and documentation | design | yes | AU-3 | `packages/zts/src/handler_contract.zig`, `packages/zts/src/spec_discharge.zig`, `docs/verification.md`, `../ZTTP-WEBSITE/` |
| 0 | AU-5 | Done: AU-5 read-only ok and status of a response | S | no | none | `packages/modules/src/net/fetch.zig`, `packages/zts/src/abi_types.zig`, `packages/zts/src/type_pool.zig`, `tests/corpus/` |
| 5 | AU-6 | Done: AU-6 one path for each way a condition is true or false | design | yes | AU-4 | `packages/zts/src/path_generator.zig`, `packages/zts/src/fault_coverage.zig`, `tests/corpus/` |
| 1 | AU-7 | Done: AU-7 read-only fields of a request | S | no | AU-5 | `packages/zts/src/abi_types.zig`, `packages/tools/src/ts_restrictions_probes.zig`, `docs/ts-restrictions.md` |
| 0 | AU-8 | Done: AU-8 required properties in verify-paths and the agent check | S | no | none | `packages/tools/src/verify_paths_core.zig`, `packages/tools/src/agent_protocol_check.zig` |
| 6 | AU-9 | Done: AU-9 a success needs the result of each critical call on its path | S | no | AU-6 | `packages/zts/src/fault_coverage.zig`, `packages/tools/src/precompile_check_run.zig`, `tests/corpus/` |
| 7 | AU-REC | Done: AU-REC owner re-record and evidence publish | measure | no | AU-7, AU-8, AU-9 | `docs/evidence.json` |
| 8 | AU-10 | Done: AU-10 a type for the HTML helper h | S | no | AU-REC | `packages/zts/src/builtin_results.zig`, `packages/zts/src/type_checker.zig`, `docs/ts-restrictions.md`, `tests/corpus/` |
| 8 | AU-11 | Done: AU-11 the value of requestText is a string | S | no | AU-REC | `packages/zts/src/abi_types.zig`, `tests/corpus/` |
| 8 | AU-12 | Done: AU-12 zttp test warns about a stub that answers another call | S | no | AU-REC | `packages/zts/src/trace.zig`, `packages/runtime/src/test_runner.zig`, `scripts/smoke-v1.sh` |
| 9 | AU-13 | Done: AU-13 refuse attributes of h that the runtime drops | S | no | AU-10 | `packages/zts/src/builtin_results.zig`, `packages/zts/src/type_checker.zig`, `docs/ts-restrictions.md`, `tests/corpus/` |
| 9 | AU-14 | Done: AU-14 a trace that replays Dict and Result values | S | no | AU-12 | `packages/zts/src/modules/internal/resolver.zig`, `packages/zts/src/trace.zig`, `scripts/smoke-v1.sh` |
| 9 | AU-15 | Done: AU-15 strict replay compares the arguments of fetch | S | no | AU-12 | `packages/zts/src/trace.zig`, `packages/runtime/src/runtime_http.zig`, `packages/runtime/src/replay_runner.zig` |
| 10 | AU-REC2 | Done: AU-REC2 owner re-record and evidence publish | measure | no | AU-11, AU-13 | `docs/evidence.json` |
| 0 | PA-B | Done: PA-B the agent verify operation reads requiredProperties | S | no | none | `packages/tools/src/agent_protocol_verify.zig`, `docs/internals/agent-protocol-v2.md` |
| 0 | PA-1 | Done: PA-1 the missing tests of the guards of authenticated | 150 calls | no | none | `packages/tools/src/precompile_check_tests.zig`, `packages/tools/src/precompile_mutants.zon`, `tests/corpus/` |
| 1 | PA-6 | Done: PA-6 a limit on the walk steps | S | no | PA-1 | `packages/zts/src/path_generator.zig`, `docs/proofs-and-receipts.md` |
| 0 | FE-R1 | Done: FE-R1 returns and the handler signature | S | no | none | `packages/zts/src/type_checker.zig`, `packages/zts/src/handler_verifier.zig`, `packages/zts/src/repair_plan.zig`, `packages/runtime/src/zruntime_tests.zig`, `docs/verification.md` |
| 0 | FE-R3 | Done: FE-R3 the deploy verdict on the check card | S | no | none | `packages/zts/src/flow_interp.zig`, `packages/zts/src/contract_types.zig`, `packages/tools/src/precompile_check.zig`, `packages/runtime/src/build_command.zig`, `scripts/test-examples.sh`, `examples/README.md` |
| 1 | FE-R2a | Blocked [owner recording]: FE-R2a compound guards | S to M | no | FE-R1 | `packages/zts/src/type_checker.zig`, `packages/zts/src/handler_verifier.zig`, `docs/typescript.md` |
| 0 | FE-R2b | Done: FE-R2b request values at run time | S | no | none | `packages/runtime/src/runtime_natives.zig`, `packages/runtime/src/handler_instance.zig` |
| 1 | FE-R2c | Done: FE-R2c request values in the check | M | no | FE-R2b | `packages/zts/src/abi_types.zig`, `packages/zts/src/type_checker.zig`, `docs/user-guide.md`, `docs/proofs-and-receipts.md` |
| 4 | W2-P10 | Deferred: P10 statement and multi-file repair lane | M | no | W2-P9 | `packages/pi/src/tools/pi_goal_candidate.zig`, `packages/pi/src/tools/pi_apply_repair_plan.zig`, `packages/pi/src/tools/repair_apply.zig`, `packages/pi/src/loop.zig`, `packages/pi/src/eval/standin/defect_seeds.zig` |
| 4 | W3-R11 | Deferred: R11 green checkpoints | M | no | W2-P9 | |
| 9 | W3-R12 | Deferred: R12 opt-in signed origin binding in attestation | M | no | FR-V2 | |
| 9 | W3-R13 | Deferred: R13 read and write split in sql.allow_queries, needs D-R13 | M-L | no | FR-V2 | `packages/proof-checker/src/residual.zig` |
| 9 | W3-R14 | Deferred: R14 runtime lifecycle and CostMeter cleanup, needs D-R14 | S-M | no | FR-V2 | `packages/zts/src/cost_meter.zig` |
| 9 | W3-SCALE | Deferred: Zig scaling benchmark step for analyzer passes, 1x to 8x | design | yes | FR-V2 | |
| 9 | RT-U1a | Done: U1a fix the false ZTS309 | 25 calls | no | FR-V2 | `packages/zts/src/type_checker.zig` |
| 9 | RT-U0 | Done: U0 Result verdict census | 120 calls | no | FR-V2 | `packages/runtime/src/proof_ratchet.zig` |
| 10 | RT-U1b | Done: U1b one totality function | 100 calls | no | RT-U1a | `packages/zts/src/parser/ir.zig`, `packages/zts/src/handler_verifier.zig`, `packages/zts/src/type_checker.zig`, `packages/zts/src/path_generator.zig`, `packages/zts/src/function_specs.zig`, `packages/tools/src/analyzer_mutants.zon` |
| 10 | RT-U2 | Done: U2 one Result-use rule | 120 calls | no | RT-U0 | `packages/zts/src/handler_verifier.zig`, `packages/zts/src/proof_ir.zig`, `packages/zts/src/type_checker.zig`, `packages/tools/src/analyzer_mutants.zon` |
| 11 | OF-U1 | Done: U1 refuse a duplicate object-literal key | 120 calls | no | RT-U2 | `packages/zts/src/parser/parse.zig`, `packages/zts/src/diagnostic_catalog.zig`, `packages/zts/src/restriction_registry.zig`, `docs/ts-restrictions.md` |
| 11 | OF-U2 | Done: U2 refuse a covered route key | 120 calls | no | RT-U2 | `packages/zts/src/route_resolution.zig`, `packages/zts/src/diagnostic_catalog.zig`, `packages/zts/src/restriction_registry.zig`, `docs/ts-restrictions.md` |
| 11 | OF-U3 | Done: U3 one literal-node rule | 120 calls | no | RT-U2 | `packages/zts/src/strict_checker.zig`, `packages/zts/src/contract_builder.zig`, `packages/zts/src/flow_interp.zig`, `packages/tools/src/analyzer_mutants.zon` |
| 12 | OF-U4 | Done: U4 one Response status rule | 160 calls | no | OF-U1, OF-U3 | `packages/zts/src/literal_node.zig`, `packages/zts/src/path_generator.zig`, `packages/zts/src/contract_builder.zig`, `packages/zts/src/type_checker.zig`, `packages/zts/src/handler_analyzer.zig`, `docs/ts-restrictions.md` |
| 12 | OF-U5 | Done: U5 route_resolution owns tables and bindings | 160 calls | no | OF-U2 | `packages/zts/src/route_resolution.zig`, `packages/zts/src/contract_builder.zig`, `packages/zts/src/effect_inference.zig` |
| 13 | OF-RR | Done: Owner re-record of the expert replay for U1, U2, and U4 (Decision 12 (a)) | measure | no | OF-U2, OF-U4 | `docs/evidence.json` |
| 14 | SI-U1 | Done: U1 one checked entry per command | 140 calls | no | OF-RR, OF-U5 | `packages/runtime/src/execution_spec.zig`, `packages/runtime/src/server.zig`, `packages/runtime/src/serve_policy_analyzer.zig`, `packages/runtime/src/handler_loader.zig`, `packages/runtime/src/live_reload.zig`, `packages/runtime/src/test_command.zig` |
| 15 | SI-U2 | Done: U2 runtimes build from the checked import bytes | 160 calls | no | SI-U1 | `packages/runtime/src/handler_instance.zig`, `packages/runtime/src/runtime_pool.zig`, `packages/runtime/src/live_reload.zig`, `packages/tools/src/precompile_imports.zig` |
| 15 | SI-U3 | Done: U3 zttp doctor and zttp test use the check settings | 60 calls | no | SI-U1 | `packages/runtime/src/cli_doctor.zig`, `packages/tools/src/check_context.zig` |
| 16 | SI-U4 | Done: U4 the expert checks use the same settings | 80 calls | no | SI-U3 | `packages/pi/src/tools/common.zig`, `packages/pi/src/tools/zts_expert_holes.zig`, `packages/pi/src/tools/pi_specs_status.zig` |
| 17 | SI-U5 | Done: U5 record the rule in D-022 | docs | no | SI-U2, SI-U4 | `docs/decisions.md`, `docs/user-guide.md`, `docs/internals/architecture.md` |

## Module sub-DAGs

| Parent | Id | Title | Needs | Files |
|---|---|---|---|---|
| FR-F4 | F4a | Done: F4a remove prove-behavior | none | `packages/tools/src/prove_behavior.zig`, `packages/tools/src/zts_cli.zig`, `packages/tools/src/cli_abuse_check.zig` |
| FR-F4 | F4b | Done: F4b remove the edit-simulate command | none | `packages/tools/src/edit_simulate.zig`, `packages/tools/src/zts_cli.zig`, `packages/runtime/src/cli_help.zig` |
| FR-F4 | F4c | Done: F4c remove the autoloop | none | `packages/pi/src/autoloop.zig`, `packages/pi/src/app.zig`, `packages/runtime/src/cli_args.zig`, `packages/runtime/src/cli_help.zig`, `build/goldens.zig` |
| FR-F4 | F4d | Done: F4d remove proofs badge and proofs export | none | `packages/runtime/src/proofs_cli.zig`, `packages/runtime/src/dev_cli.zig`, `tooling/release_check.zig` |
| FR-F1 | F1a | Done: F1a convert the test-cli fixtures and feature-probes.ts | none | `examples/handler/feature-probes.ts` |
| FR-F1 | F1b1 | Done: F1b1 waking join and the first half of the zruntime fixtures | none | `packages/runtime/src/zruntime_tests.zig` |
| FR-F1 | F1b2 | Done: F1b2 the other zruntime fixtures and the benchmark sources | F1b1 | `packages/runtime/src/zruntime_tests.zig`, `packages/runtime/bench/compile_benchmark.zig` |
| FR-F1 | F1c | Done: F1c server_test fixtures and the utils.ts example | F1a, F1b2 | `packages/runtime/src/server_test.zig`, `packages/runtime/src/example_census_test.zig`, `examples/handler/utils.ts` |
| FR-F1 | F1d1 | Done: F1d1 unchecked bytecode for the 31 class (b) tests | F1c | `packages/runtime/src/handler_instance.zig`, `packages/runtime/src/unchecked_bytecode.zig`, `packages/runtime/build.zig`, `packages/runtime/src/server_test.zig`, `packages/runtime/src/engine_adapter.zig`, `packages/runtime/src/runtime_pool.zig`, `packages/runtime/src/zruntime_tests.zig` |
| FR-F1 | F1d2 | Done: F1d2 the runtime rule | F1d1 | `packages/zts/src/source_frontend.zig`, `packages/runtime/src/handler_instance.zig`, `packages/zts/src/pipeline.zig`, `docs/internals/api-reference.md`, `scripts/release.sh`, `packages/runtime/bench/benchmark.zig`, `packages/runtime/src/zruntime_tests.zig` |
| FR-F1 | F1d3 | Done: F1d3 the CLI rule | F1d2 | `packages/runtime/src/runtime_cli.zig`, `packages/tools/src/check_context.zig`, `packages/tools/src/zts_cli.zig`, `packages/runtime/src/live_reload.zig`, `packages/runtime/src/serve_policy_unavailable.zig`, `packages/tools/src/precompile_check_run.zig`, `scripts/smoke-v1.sh` |
| FR-F1 | F1d4 | Done: F1d4 the retired-module deletions and the docs | F1d3 | `packages/runtime/src/runtime_cli.zig`, `packages/zts/src/pipeline.zig`, `docs/cli.md`, `docs/decisions.md`, `CHANGELOG.md` |
| FR-T4 | T4a | Done: T4a classify the frontend tests | none | `docs/plans/2026-12-02-t4a-frontend-test-classification.md` |
| FR-T4 | T4-0 | Done: T4-0 keyword type names | T4a | `packages/zts/src/type_names.zig`, `packages/zts/src/source_frontend.zig`, `packages/zts/src/parser/root.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/tools/src/precompile_check_tests.zig`, `packages/pi/src/tools/common.zig`, `packages/tools/src/analyzer_mutants.zon`, `docs/ts-restrictions.md`, `packages/tools/src/ts_restrictions_probes.zig`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-1 | Done: T4-1 signatures and annotations | T4-0 | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon` |
| FR-T4 | T4-0b | Done: T4-0b ambient names as type parameters | T4-1 | `packages/zts/src/type_names.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `docs/ts-restrictions.md`, `packages/tools/src/ts_restrictions_probes.zig`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-2 | Done: T4-2 predicates | T4-0b | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/tools/src/bytecode_identity_golden.txt`, `tests/corpus/` |
| FR-T4 | T4-3 | Done: T4-3 explicit calls | T4-2 | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon` |
| FR-T4 | T4-3b | Done: T4-3b any as an explicit type argument | T4-3 | `packages/zts/src/parser/parse.zig`, `packages/tools/src/precompile_check_tests.zig`, `packages/pi/src/tools/common.zig`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-3c | Done: T4-3c the authored count of explicit type arguments | T4-3b | `packages/zts/src/type_env.zig`, `packages/zts/src/type_checker.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `CHANGELOG.md` |
| FR-T4 | T4-3d | Done: T4-3d the combined opener of an explicit call | T4-3c | `packages/zts/src/parser/type_syntax_scan.zig`, `packages/zts/src/parser/type_syntax.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/pi/src/tools/common.zig`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-3e | Done: T4-3e the grammar of a type parameter list | T4-3d | `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/parser/parse.zig`, `packages/zts/src/parser/type_syntax_scan.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/tools/src/ts_restrictions_probes.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/pi/src/tools/common.zig`, `docs/ts-restrictions.md`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-3f | Done: T4-3f empty generic lists | T4-3e | `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/parser/type_syntax.zig`, `packages/zts/src/parser/type_syntax_scan.zig`, `packages/zts/src/parser/parse.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/tools/src/precompile_check_tests.zig`, `packages/tools/src/ts_restrictions_probes.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/pi/src/tools/common.zig`, `docs/ts-restrictions.md`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-4 | Done: T4-4 generic owners | T4-3f | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `tests/corpus/` |
| FR-T4 | T4-4b | Done: T4-4b type argument count at a type reference | T4-4 | `packages/zts/src/type_names.zig`, `packages/zts/src/source_frontend.zig`, `packages/zts/src/parser/error.zig`, `packages/zts/src/diagnostic_catalog.zig`, `packages/tools/src/json_diagnostics.zig`, `packages/tools/src/precompile_check_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/ts_restrictions_probes.zig`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/pi/src/tools/common.zig`, `docs/ts-restrictions.md`, `CHANGELOG.md`, `tests/corpus/` |
| FR-T4 | T4-5 | Done: T4-5 declarations and brands | T4-4b | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/tools/src/bytecode_identity_golden.txt`, `packages/pi/src/tools/common.zig`, `tests/corpus/` |
| FR-T4 | T4-6 | Done: T4-6 lowering, type-only modules, and runtime | T4-5 | `packages/zts/src/typed_frontend_tests.zig`, `packages/zts/src/pipeline_tests.zig`, `packages/tools/src/analyzer_mutants.zon`, `packages/tools/src/diagnostic_corpus_gate.zig`, `packages/tools/src/bytecode_identity_golden.txt`, `tests/corpus/` |
| FR-T4 | T4-7 | Done: T4-7 predicate whitespace trim | T4-6 | `packages/zts/src/parser/type_syntax_parser.zig`, `packages/zts/src/typed_frontend_tests.zig`, `packages/tools/src/analyzer_mutants.zon` |
| FR-S2 | S2a | Done: S2a differential baseline of compile output | none | `packages/tools/src/` |
| FR-S2 | merge | Done: S2 merge of the check and compile drivers | S2a | `packages/tools/src/precompile.zig`, `packages/tools/src/precompile_check_run.zig`, `packages/runtime/src/build_command.zig` |
| W2-P9 | P9b | Deferred: P9b atomic batch fill_holes | none | `packages/pi/src/tools/zts_expert_fill_hole.zig`, `packages/pi/src/tools/zts_expert_holes.zig` |
| W2-P9 | P9c | Deferred: P9c contract-card and route skeletons | P9b | `packages/pi/src/expert_workflow.zig`, `packages/pi/src/eval/standin/hole_seeds.zig` |
