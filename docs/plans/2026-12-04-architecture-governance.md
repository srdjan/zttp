# Architecture governance

Status: active, started 2026-12-04. The owner asked for incremental, verified reduction of
architectural entropy, run without a stop between rounds.
Branch: `governance/entropy`, in the worktree `.claude/worktrees/governance`, made from local
`main` at `4ee6ab3f`. Nobody pushes.

This file owns the task pool, the progress record, and the decisions that wait for the owner.
`docs/decisions.md` stays the one registry of standing decisions. The table "Owner of each
fact" in `docs/internals/architecture.md` stays the one map of canonical owners.

## Rules for each round

1. A round removes a second implementation, migrates every caller, and deletes the old code in
   the same commit. A round does not add a layer without a caller migration.
2. A round does not edit the files of the open Foundation reset units (T4-5 to T4-7, T3, S2,
   S3b, S4, S7, F5) when that unit has not started. A finding inside those files goes to the
   pool with the tag `after FR`.
3. A round does not move model-visible output (D-012), stored data readers (D-017), the kernel
   independence (D-005), or `docs/ts-restrictions.md`.
4. A behavior change that a user can observe waits for an owner decision, except a defect fix
   with a failing test first.
5. Each commit passes `bash scripts/verify.sh` with `DEEPSEEK_API_KEY` unset and the private
   cache `/tmp/zttp-gov-cache`.
6. Each canonical owner gets an anti-regression check when a gate can express the rule.

## Architecture map (2026-12-04)

Packages and dependency direction, from `build.zig`, `build/`, and each package `build.zig`:

| Layer | Package | Imports |
|---|---|---|
| 0 | `zttp-sdk`, `proof-checker` | nothing (proof-checker is the D-005 leaf) |
| 1 | `modules` | `zttp-sdk` |
| 2 | `zts` tiers: base, contracts, engine, compiler | lower tiers only, gated by `test-zts-layering` |
| 3 | `tools` (`project_config`, `zts_cli`) | `zts`, `proof-checker` |
| 4 | `pi` | `zts`, `zts_cli`, `project_config` |
| 5 | `runtime` (`zttp`, `zttp-runtime`) | `zts`, `proof-checker`, `project_config`, `zts_cli`, `pi` |

No package cycle exists. `scripts/module-boundary.allow` (54 rows) gates which `zts` internal
modules each consumer reaches. Inside packages, the scan found 62 two-file import cycles. Most
are a split file and its facade that import each other.

The six read-only scans of 2026-12-04 covered shared utilities, configuration and CLI parsing,
errors and output, module boundaries, gates and tooling, and data formats. Their findings are
the pool below. A finding is "confirmed" only after the lead read the code.

## Task pool

Value: H (removes a defect or a drift that already happened), M (removes a duplicate with
callers), L (cleanup). State: `open`, `done <commit>`, `pending owner`, `after FR`,
`rejected` (with the reason).

### Documentation and gates

| Id | Finding | Value | State |
|---|---|---|---|
| F4 | Six docs give self-extract format 7. S1 moved `FORMAT_VERSION` to 8 at `455c738a`, and no gate caught it | H | done (round 1) |
| G1 | `zts-graph-gate import-graph` has no caller: no step, script, or doc | M | done (round 3) |
| G2 | Three tools check the text of `scripts/release.sh` | M | open |
| G3 | Four build files hold the same `add` helper; 20 `.filters` arguments do nothing | L | open |
| G4 | `check-kernel-safety.sh` and `kernel_safety_gate.zig` repeat the file floor of `kernel-leaf` | M | open |
| G5 | Seven shell gates parse Zig registries with awk | M | open |

### Configuration and CLI

| Id | Finding | Value | State |
|---|---|---|---|
| C1 | `zttp serve` outside a project binds 8080; a project and `zttp init` use 3000 | H | pending owner (P1) |
| C2 | `requiredPropertyProblem` exists in `project_config.zig` and in `pi/src/aggregate_proof.zig`; D-021 names `project_config` | M | open |
| C3 | `zttp` command metadata is in `dev_cli.commands` and in the static text of `cli_help.zig`; the text drifted | M | open |
| C4 | `zts` and `zttp` each map the same usage errors; the no-project message differs | M | open |
| C5 | `$HOME/.zttp` is built in four places with three empty-HOME behaviors | M | open |
| C6 | Five environment wrappers treat a blank value in three ways | M | open |
| C10 | The outbound fetch timeout and size limit have defaults in two files | L | open |

### Errors and output

| Id | Finding | Value | State |
|---|---|---|---|
| E1 | About eight text renderers for one diagnostic; some drop the ZTS code | M | after FR (S2) |
| E6 | Seven write-all helpers for a file descriptor; `trace.writeAll` is unused and can loop | M | open |
| E7 | Two `console` builtins print the same value differently | M | pending owner (P2) |
| E9 | Exit code 2 has five meanings | M | pending owner (P3) |
| E11 | `zttp verify` used `std.http.Client` with no deadline and hung on a silent server (confirmed by a test) | H | done (round 2) |

### Data formats

| Id | Finding | Value | State |
|---|---|---|---|
| F1 | Two writers and two readers of the trace lines; the readers disagree on overflow | M | open |
| F2 | Eight diagnostic JSON writers with two field namings | M | pending owner (P4, D-012) |
| F3 | `ledger.readLastSessionSummary` reads the journal without the typed decoder | M | open |
| F5 | `verify_cli.zig` spells the attestation route and claim keys outside `attest/` | M | open |

### Modules and utilities

| Id | Finding | Value | State |
|---|---|---|---|
| M1 | `runtime/src/engine_adapter.zig` only forwards calls; it exists for a shell gate on 3 files | M | pending owner (P5) |
| M2 | `handler_contract.zig` re-exports 55 names of `contract_types.zig` | M | open |
| M3 | Unused re-exports: 4 names of the `zts` root internal tier, `jwt_auth` in `engine_root.zig` | L | open |
| U1 | `module_spec_render.zig` and `handler_analyzer.zig` write raw control bytes into JSON (probable defect) | H | open |
| U2 | `repair_validator.zig` judges assignments differently from `canonicalize.zig` (probable defect) | H | open |
| U3 | Twelve JSON string escapers; `json_utils.writeJsonString` is the owner | M | open |
| U4 | Ten length-framed hash helpers; the bytes are stored or golden | M | open |

## Decisions that wait for the owner

Each decision has a recommended option. Work on other items continues.

- P1 (C1, default serve port). (a) One default, 3000, owned by `project_config`. (b) Keep 8080
  outside a project. Recommendation: (a).
- P2 (E7, console output). (a) The runtime console becomes the one implementation. (b) The
  `zts` builtin becomes the one implementation. Recommendation: measure both outputs first.
- P3 (E9, exit codes). (a) A typed exit code set: 1 for failure, 2 for usage error only.
  (b) Keep the per-command codes. Recommendation: (a), because scripts read these codes.
- P4 (F2, diagnostic JSON field names). Waits for the D-012 re-record window.
- P5 (M1, engine adapter). (a) Delete the adapter and the shell rule that needs it.
  (b) Keep the server boundary and enforce it in `module_boundary_gate.zig`.
  Recommendation: (b), because the boundary is a real rule and the shell gate covers 3 files.

## Progress

| Round | Ids | Commit | Evidence |
|---|---|---|---|
| 1 | F4 | `08aadef4` | `check-docs-drift.sh` passes, and fails when one doc says format 7; `verify.sh` exit 0 |
| 2 | E11 | `fe82e44c` | the new loopback test failed with a 30 s timeout before the fix; unfiltered `test-cli` 765 passed, 1 skipped, 0 failed; `verify.sh` exit 0 |
| 3 | G1 | recorded at the next commit | `import-graph`, its Tarjan report, and the unresolved-import list that only it read are deleted (330 lines); `verify.sh` exit 0 |
