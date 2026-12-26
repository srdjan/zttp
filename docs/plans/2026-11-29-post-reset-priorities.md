# Post-reset priorities schedule

Status: Wave 1 (`P1` to `P7`, including `P6b`) complete on 2026-11-29 and shipped
in v0.28.0. The [Wave 2 window plan](2026-12-21-wave-2-window.md) replaces `P8`,
`P9`, and `P11`. `P10` and Wave 3 are deferred in the [plan DAG](../plan_dag.md).
Base: local `main` at `e2e39b2e`.

Wave 1 commits landed on local `main`:
- `P1`: `332d955e` (symbiosis telemetry, veto outcomes, `repair_plan_ids`)
- `P2`: `d7562c13` (single-module `>64` `Result` unclassified/unproved refusal)
- `P3`: `97ef9fcf` (`check-proof-swallow` on `packages/pi` + copy-on-write `coerceValue` + 89/89 export immutability census)
- `P4`: `775711f2` (`requiredProperties` in `check`/`build`/`deploy`, `D-021` superseding `D-020`)
- `P5`: `60a91b1f` (`zttp verify --max-build-age` + loopback HTTP test suite)
- `P6a`: `aab48537` (`dictFromEntries`, `mapError`/`orElse`, `dictFold` typing)
- `P7`: `7dd219b7` (`if (r.ok)` narrowing on named union and record aliases)
- `P6b`: `792a7278` (contextual literal widening + mutable container invariance; 0/13 `D-012` replay divergence)

Derived from the first-principles repository study reviewed with Fable and
Codex astra and revised across ten owner-approved fresh-eyes critiques. Work
already scheduled in the active [Foundation reset plan](2026-11-28-foundation-reset-plan.md)
(`T1` to `T4`, `D1`, `D2`, `C1`, `S1` to `S5`, `S7`, `F1` to `F4`, `V1`, `V2`)
is excluded from this queue.

## Authority and sequencing rules

- **No overlapping plans**: [Foundation reset](2026-11-28-foundation-reset-plan.md)
  remains the sole active execution plan; its unit status is in the
  [plan DAG](../plan_dag.md). Wave 1
  (`P1` to `P7`, including `P6b`) was authorized out-of-band by the owner on
  2026-11-29 and landed on local `main` with zero `D-012` divergence and zero
  `D-005` kernel edits. Wave 2 (`P8` to `P11`) and Wave 3 stay queued behind
  Foundation reset `V2`, per [advisor-plans/README.md](../../advisor-plans/README.md).
- **Standing constraints preserved**:
  - `D-004` ([decisions.md](../decisions.md)): interpreter stays the single
    execution path.
  - `D-005` ([decisions.md](../decisions.md)): `packages/proof-checker` stays a
    zero-allocation, zero-I/O leaf. Neither Wave 1 nor Wave 2 edits the kernel.
  - `D-012` ([decisions.md](../decisions.md)): every model-visible or
    hash-moving change waits for one batched DeepSeek re-record window (Wave 2).
    `zig build test-expert-app` runs with `.replay_mode = false`, so any Wave 1
    change that alters live repair or diagnostic replay stops and joins Wave 2.
  - `D-017` ([decisions.md](../decisions.md)): stored journals, ledgers,
    contracts, and policy files keep backwards readers. `ZTE4` `decodeEnvelope`
    rejects unknown event kinds (`error.CorruptEventsLog`), so new telemetry
    uses optional keys inside `session_summary`.
- **Ranking order**: follows the three legs of [roadmap.md](../roadmap.md#agent-compiler-agenda)
  and [STRATEGY.md](../../STRATEGY.md) — truth of the provable set, empirical
  measurement of the gap, then moving the expert loop from rejection toward
  construction.

## Wave 1: immediate post-reset (offline, zero D-012, zero D-005) — Complete

Landed on local `main` on 2026-11-29 (`332d955e` to `792a7278`). No item in
Wave 1 edited `packages/proof-checker` or opened a paid DeepSeek recording
window.

| Slot | Item | Scope and rationale | Cost | Depends on | Primary files | Completion check |
| --- | --- | --- | --- | --- | --- | --- |
| `P1` | Symbiosis telemetry (`zttp ledger stats`) and repair provenance (`repair_plan_ids`) | Read already-persisted `compiler_authored_apply_count` and `verified_change_set_count` in `ledger.zig`; record `D-017`-safe optional per-code veto-outcome counts (`salvaged`, `compiler_repaired`, `model_retry`, `exhausted`) inside `session_summary`; switch `loop.zig` receipt writes to `change_set_receipt.buildWithProvenance`. Starts accumulating live data to order `P10` (`R5`). | S-M | Foundation reset `V2` | `packages/pi/src/ledger.zig`, `packages/pi/src/session/events.zig`, `packages/pi/src/agent.zig`, `packages/pi/src/loop.zig`, `packages/pi/src/change_set_receipt.zig` | `zig build test-expert-app` verifies exact `compiler_authored` share, per-code veto histogram, legacy `v4` journal compatibility, and `repair_plan_ids` in compiler-repaired `receipt.json`. |
| `P2` | Close single-module `>64` `Result` unclassified certificate fallback | Refuse `!inputs.evidence.results_classified` (and `proofHasResultEvents && !results_proved`) unconditionally in `proof_certificate.zig`, matching multi-module `foldEvidence` rather than downgrading to a passing `.tested` edge over zero Result IR events under `policy.production`. Zero `packages/proof-checker` edits. | S | Foundation reset `S2`, `V2` | `packages/runtime/src/proof_certificate.zig`, `packages/runtime/src/build_command.zig` | 65-`Result` single-module probe is refused by `zttp build` and `zttp deploy` with a failing test written first; `zig build test-cli` and `zig build test-proof-ratchet` pass. |
| `P3` | Extend `check-proof-swallow` to `packages/pi` and enforce builtin argument immutability | Add `aggregate_proof.zig`, `workspace_snapshot.zig`, and `change_transaction.zig` to `scripts/check-proof-swallow.sh` with audited allowlist rows; make `validate.coerceValue` copy-on-write (removing the manual clone workaround in `decode.zig`); add a behavioral census over `builtin_modules.all` proving no export mutates aliased JS object or array arguments. | S-M | Foundation reset `V2` | `scripts/check-proof-swallow.sh`, `scripts/proof-swallow.allow`, `packages/modules/src/security/validate.zig`, `packages/modules/src/security/decode.zig`, `packages/zts/src/builtin_modules.zig` | `zig build test-proof-swallow`, `zig build test-modules`, and `zig build test-zts` pass with the new `packages/pi` scan coverage and behavioral immutability census. |
| `P4` | Enforce `zttp.json` `requiredProperties` in `check`, `build`, and `deploy` | Close the gap where `zttp expert` enforces `requiredProperties` while manual edits bypass it in `zttp check`, `build`, and `deploy`. Builds on Foundation reset `S2`'s unified check/compile driver. Requires owner Decision `D-P4` superseding `D-020`. | S-M | Foundation reset `S2`, `V2`; Decision `D-P4` | `packages/tools/src/project_config.zig`, `packages/tools/src/precompile_check_run.zig`, `packages/runtime/src/build_command.zig`, `packages/runtime/src/deploy_command.zig`, `docs/decisions.md` | `zig build test-cli` and `zig build test-precompile` verify `zttp check`, `build`, and `deploy` refuse a handler missing a configured `requiredProperties` entry and accept one discharging it. |
| `P5` | `zttp verify <url>` automated loopback HTTP suite and `--max-build-age` | Close the untested network path recorded in [docs/plans/README.md](README.md) by testing `verify_cli.run` over loopback sockets across exit codes `0`, `2`, `3`, `4`, `5` and digest mismatch, and add `--max-build-age` checking against `signed_at_unix`. | S | Foundation reset `V2` | `packages/runtime/src/verify_cli.zig` | `zig build test-cli` covers every `verify_cli.run` exit code and `--max-build-age` boundary over live loopback HTTP responses. |
| `P6` | Untyped-producer closure (`R3b`) and sequenced container invariance (`R3a`) | `P6a` (`R3b`): type remaining `null_type_idx` producers (`dictFromEntries`, `mapError`/`orElse`, mismatched `dictFold`) in `type_checker.zig` and `builtin_results.zig` without touching `TypePool` OOM sentinels. `P6b` (`R3a` spike first): measure fallout in a worktree after adding contextual literal widening at `var_decl`/`return`/call sites before making mutable `t_array`, mutable `t_record` fields, and mutable `t_tuple` invariant in `type_pool.zig`. Land `P6b` in Wave 1 if `test-expert-app` replay stays unchanged; otherwise fold `P6b` into Wave 2. | M-L | Foundation reset `F1`, `T3`, `S4`, `V2` | `packages/zts/src/type_checker.zig`, `packages/zts/src/type_pool.zig`, `packages/zts/src/builtin_results.zig`, affected fixtures | Alias-mutation probes (array, record, tuple) and untyped-builtin escape probes fail with `ZTS200`; `{ x: "hello" }`, `["a"]`, `[]`, and `readonly` widening pass (`zig build test-zts`, `zig build test-diagnostic-corpus`, `zig build test-expert-app`). |
| `P7` | `if (r.ok)` boolean discriminant narrowing on named record and union aliases | Resolve `t_ref` on both the union and member records in `extractBooleanDiscriminantGuard` so `if (r.ok)` and `if (!r.ok)` match `if (r.ok === true)`. Runs while `type_checker.zig` is warm right after `P6`. | S | `P6` | `packages/zts/src/type_checker.zig` | `zig build test-zts` and `zig build test-expert-app` verify `if (r.ok)` and `if (!r.ok)` narrow named union aliases and unions of named record aliases with zero replay drift. |

## Wave 2: next batched D-012 / F5 re-record window

Superseded on 2026-12-21: the [Wave 2 window plan](2026-12-21-wave-2-window.md)
replaces `P8`, `P9`, and `P11`. `P10` waits for evidence.

All model-visible and hash-moving improvements batch into one owner-authorized
DeepSeek re-record window (Decision `D-W2`) after Wave 1 closes, `P1` telemetry
has populated real veto frequencies, and Foundation reset `F2`, `F3`, and `S3b`
are complete.

| Slot | Item | Scope and rationale | Cost | Primary files | Completion check |
| --- | --- | --- | --- | --- | --- |
| `P8` | Response custom headers (`D-019`) with header taint flow | Admit `headers` in `Response` init (lifting `ZTS203` refusal), propagate taint/defense analysis through header values, and bump `flow_analyzer_version` from `11` to `12`. | M-L | `packages/zts/src/type_checker.zig`, `packages/zts/src/flow_interp.zig`, `packages/zts/src/flow_checker.zig`, `packages/pi/src/expert_codegen_record.zig` | `Response.json(body, { status: 200, headers: { "cache-control": "no-store" } })` passes `zts check`, secrets in header values fail `ZTS400`, and `zig build test-zts` passes. |
| `P9` | Contract-card typed-hole frames, contextual `expectedTypeForHole`, and batch `fill_holes` | Sequenced in three sub-units: `P9a` propagates contextual `expectedType` into `expectedTypeForHole` (replacing enclosing `return_type`) and refuses unfilled `hole()` in `aggregate_proof.prove`; `P9b` replaces single-site disk splicing with atomic batch `fill_holes`; `P9c` emits deterministic contract-card / route skeletons in `expert_workflow.zig` with pre-emitted imports and `Result` guards. | L | `packages/zts/src/contract_builder.zig`, `packages/pi/src/aggregate_proof.zig`, `packages/pi/src/tools/zts_expert_fill_hole.zig`, `packages/pi/src/tools/zts_expert_holes.zig`, `packages/pi/src/expert_workflow.zig`, `packages/pi/src/standin/hole_seeds.zig` | Non-return holes report exact contextual `expectedType`; unfilled `hole()` is rejected by `aggregate_proof.prove`; batch `fill_holes` fills 2+ interdependent holes atomically; paired contract-scaffold seeds pass with 0 veto retries (`zig build test-zts`, `zig build test-standin`). |
| `P10` | Materialized-snapshot statement and multi-file repair lane | Wire `applyStatementIntent` (`replace_chained_ternary_with_match`) in `pi_apply_repair_plan.zig`, pass `zttp.json` `requiredProperties` into `loop.zig`'s repair call, and evaluate multi-file repairs against materialized `Snapshot` paths rather than disk. Prioritize candidate repairs using `P1`'s observed per-code veto histogram. | M | `packages/pi/src/tools/pi_goal_candidate.zig`, `packages/pi/src/tools/pi_apply_repair_plan.zig`, `packages/pi/src/tools/repair_apply.zig`, `packages/pi/src/loop.zig`, `packages/pi/src/standin/defect_seeds.zig` | Statement-level and materialized multi-file `.compiler_repair` seeds land with 0 model retries while enforcing `requiredProperties` (`zig build test-standin`, `zig build test-expert-app`). |
| `P11` | Frontend diagnostic catalog reach, post-`F3` corpus expansion, and single `D-012` re-record | Track frontend/type diagnostic reach per-producer against `diagnostic_catalog.zig` (keeping `rule_registry.zig` semantic-only), expand `record_corpus` to cover `ZTS3xx`, `ZTS6xx`, `POLxxx`, and multi-hole tasks, fold in Foundation reset `S3b` opcode/semantics cleanup if `S3a` retired the 8 opcodes, and run the single owner DeepSeek re-record. | L | `packages/zts/src/diagnostic_catalog.zig`, `packages/pi/src/expert_codegen_eval.zig`, `packages/pi/src/expert_codegen_record.zig` | Frontend/type reach reports per-producer without breaking `rule_registry` comptime invariants; expanded replay and `bash scripts/verify.sh` pass cleanly after the single re-record. |

## Wave 3: tracked backlog (unscheduled ahead of Waves 1 and 2)

Valid improvements retained from the study, intentionally held behind Waves 1
and 2 or awaiting a separate product/architecture gate:

- **Green Checkpoints (`/checkpoints`) with policy-reverified source + journal
  fork/rewind** (`R11`, cost `M`): F3 of
  [2026-11-14-expert-interface-options.md](2026-11-14-expert-interface-options.md)
  (`F6` interaction surface). Schedule after `P9` settles the typed-hole turn
  workflow; must re-verify restored bytes against current `policy_hash`, commit
  via `RecoveredWorkspace.commit`, and disclose that SQLite rows are not rolled
  back.
- **Runtime lifecycle and `CostMeter` cleanup** (`R14`, cost `S-M`): two small
  units — fast idle keep-alive teardown wake plus `--timeout-ms` CLI flag (can
  slot opportunistically into runtime lifecycle work), and resolving the
  disconnected `CostMeter` fuse (`unit 9g`, blocked on Decision `D-R14`).
- **Opt-in signed origin binding in attestation** (`R12` Unit 2, cost `M`):
  receipt slice 2 in [roadmap.md](../roadmap.md#current-limitations); keep
  opt-in so single-binary staging-to-production promotion stays intact.
- **Author-facing read/write split in `sql.allow_queries` JSON policy** (`R13`,
  cost `M-L`): enables `.sql` in `packages/proof-checker/src/residual.zig`.
  Requires explicit owner Decision `D-R13` to reopen `D-005` plus `D-017`
  backwards-compatible parsing of existing flat `allow_queries` JSON.

## Owner decisions required before dispatch

| ID | Decision | Recommended default | Gates |
| --- | --- | --- | --- |
| `D-P4` | *(Decided 2026-11-29 as `D-021` in `775711f2`)* Supersede `D-020` so `zttp.json` `requiredProperties` is enforced by `zttp check`, `build`, and `deploy`. | Option (a) adopted and implemented in `P4`. | `P4` (done) |
| `D-W2` | Open the next single batched `D-012` DeepSeek re-record window after Foundation reset `V2` closes. | (a) Batch `P8` (`D-019`), `P9` (`R4`), `P10` (`R5`), `P11` (`R6`), and `S3b` cleanup into one recording pass. | Wave 2 (`P8` to `P11`) |
| `D-R14` | Disposition of the disconnected `CostMeter` fuse (`unit 9g`). | (a) Delete `CostMeter` and unused `cost_ceilings` plumbing unless unpromoted advisory incident logging is wanted. | Wave 3 (`R14` Unit A) |
| `D-R13` | Authorize a `D-005` kernel edit to `packages/proof-checker/src/residual.zig` for computed SQL read/write guards. | (a) Keep deferred until a concrete handler workload requires computed SQL templates. | Wave 3 (`R13`) |

## Considered and refused

Recorded so they do not re-enter scheduling without new evidence:

- **Mandatory `suite_run` test-gating on `zttp expert` approval**: refused
  under `D3R` ([2026-11-14-expert-result-card-plan.md](2026-11-14-expert-result-card-plan.md))
  because `change_set.zig` restricts writes to `.ts` files, so gating approval
  on pre-existing `.test.jsonl` assertions blocks valid route changes.
- **Standalone `/metrics` endpoint**: refused under
  [STRATEGY.md](../../STRATEGY.md) (general-runtime feature parity non-goal).
