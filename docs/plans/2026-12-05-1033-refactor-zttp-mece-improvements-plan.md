---
title: "ZTTP: five architecture improvements"
date: 2026-12-05
type: refactor
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# ZTTP architecture improvements

## Goal Capsule

**Objective.** Developers can rely on the compiler result they see when they run a handler or build a deployment. Maintainers can show which checks establish that behavior. Expert spends fewer model retries on one measured rejection that the compiler can repair.

**Authority.** This file owns the five recommendations and their acceptance criteria. The [Foundation reset plan](2026-11-28-foundation-reset-plan.md#s2-one-driver-for-check-and-compile-design) owns the specification for the shared check and compile driver. The [plan DAG](../plan_dag.md) owns active status and dependencies. The [decision ledger](../decisions.md) governs behavior. The source review used commit `119319a9`.

**Execution.** The ZTTP maintainer integrates independently reviewable units on local `main`. The maintainer records each unit in a separate commit where it changes files. The project owner approves execution of this proposal and any new standing behavior decisions.

## Product Contract

### Requirements

| Requirement | Observable result |
| --- | --- |
| R1. Expert repair | One measured, recurring veto produces a compiler repair. A paired offline run shows fewer model retries for that case. |
| R2. Compiler parity | Existing check and compile diagnostics, exit codes, contracts, and bytecode retain their established results after the driver consolidation. |
| R3. Deployment acceptance | A self-contained binary exercises a proof-dependent feature after acceptance. A corresponding refused binary stops before it serves. |
| R4. Source identity | The full CLI check and source execution use the same handler bytes and local imports. A rejected reload leaves the previous handler available. |
| R5. Verification coverage | Each deleted check has a retained check that covers its public behavior and failure cases. The full route still runs the standalone runtime suite and CLI smoke. |

### Acceptance examples

- A project with a warning keeps exit status `2` from `zttp check`. A refused program keeps exit status `1` and its diagnostic code and location.
- A serve candidate returns `old` from a dependency. An edit on disk cannot cause a checked generation to return `new` until the new candidate passes the check.
- An accepted guarded artifact returns HTTP `200` with body `present` for the existing allowed fixture. The valid artifact still returns `500` for the fixture outside policy.
- The paired Expert fixture moves one selected rejection from `model_retry` to `compiler_repaired`. The receipt identifies the repair and the final handler still passes the veto.

### Scope

The plan covers one repair family, the existing check and compile driver project, source execution, one artifact acceptance pair, and a bounded review of gate coverage. Hosted deployment, language changes, new agent tools, and new proof properties are outside this scope.

## Planning Contract

### Technical decisions

1. **Keep one analysis driver under the Foundation reset.** The recommended approach is to extend its existing parity baseline and use its design review. A parallel driver project would assign the same analysis to two owners.
2. **Bind source execution to the checked inputs.** The recommended approach is to reuse the source-reading boundary and give check and execution one owned set of source bytes. A second full check would add work and still require a stable input.
3. **Keep artifact acceptance independent.** The recommended approach is to extend the existing packaged guard fixture. A checker-only test leaves startup wiring and the live capability decision outside its scope.
4. **Choose the Expert repair from evidence.** The recommended approach is to use actual retry counts and a scripted case. A repair chosen from frequency alone could spend work on vetoes the current compiler already resolves.
5. **Remove only proven duplicate checks.** The recommended approach is to compare exact test inputs, modes, and failure outcomes. Shared files or similar step names give no coverage verdict.

### Dependencies

| Unit | Requirement | Prerequisite |
| --- | --- | --- |
| U1. Record check and compile behavior | R2 | Existing Foundation reset prerequisites. The baseline specification includes both check and compile outputs. |
| U2. Consolidate the analysis driver | R2 | U1 (record check and compile behavior) and the existing driver design review |
| U3. Bind source execution to checked bytes | R4 | U2 (consolidate the analysis driver). |
| U4. Exercise packaged proof acceptance | R3 | Existing guard fixture and artifact test helpers |
| U5. Repair one recurring Expert veto | R1 | A local tally and a reproducible case. The proposed Wave 2 schedule governs statement repair. |
| U6. Review duplicate verification checks | R5 | Capture current routes early. Review deletion candidates after the affected units land. |

Each unit gets one turn per dispatch. Each handback identifies the changed files, check results, and open issues. The maintainer reviews the handback before dispatching the next turn.

### Input and authority flow

```text
Source serving
  file identity and captured source bytes
  -> full CLI check with project settings
  -> accepted source and matching policy
  -> server, handler fixture, or replay

Packaged serving
  loaded artifact sections
  -> consumer reconstructs the executable graph and checks the certificate
  -> only accepted properties and guards become active
  -> handler pool and HTTP requests

Expert repair
  scripted draft -> compiler veto -> candidate repair -> existing veto and approval
  -> receipt and applied edit, or the existing model retry
```

## Implementation Units

### U1. Record check and compile behavior

**Owner and files.** The compiler maintainer follows the Foundation reset [differential baseline](2026-11-28-foundation-reset-plan.md#s2-one-driver-for-check-and-compile-design). Its current specification lists compile outputs. The plan owner adds exact check exit status and diagnostic bytes to that specification before execution. The work uses `packages/tools/src/precompile_check_tests.zig`, `packages/runtime/src/build_command.zig`, the diagnostic corpus, and the bytecode identity gate.

Run a small accepted, warning, and refused set first. Include a handler with a local import. Scale the same runner to the tracked corpus and examples in the existing inventory. Apply the existing dispositions for helper files. Run from a fixed project root with repository-relative paths.

**Acceptance.** The baseline records the input revision and the fixture inventory. The gate refuses an empty or incomplete inventory. Two runs over the same input produce the same record. A deliberate wrong expected diagnostic or digest makes the comparison fail.

**Checks.** Use the baseline checks in the Foundation reset specification.

### U2. Consolidate the analysis driver

**Owner and files.** The compiler maintainer uses the [Foundation reset S2 design unit](2026-11-28-foundation-reset-plan.md#s2-one-driver-for-check-and-compile-design). Its current entry points are `precompile.zig`, `precompile_check_run.zig`, `precompile_graph_check.zig`, and `build_command.zig`.

The design assigns one owner to the analysis result. Check and compile each keep their existing output and error rules. The design preserves the separate dependency reads required by [D-006](../decisions.md#d-006-check-retains-its-separate-imported-file-traversals).

**Acceptance.** The baseline from U1 (record check and compile behavior) compares equal before and after. The cases cover a valid single file, an imported graph, a warning, a refusal, and project-required properties. A refused build publishes no artifact.

**Checks.** Use every gate in the Foundation reset S2 unit. Include the exact before and after comparison in the result.

### U3. Bind source execution to checked bytes

**Owner and files.** The runtime maintainer traces `runtime_cli.zig`, `serve_policy_analyzer.zig`, `execution_spec.zig`, `handler_loader.zig`, `server.zig`, `handler_instance.zig`, and `live_reload.zig` under `packages/runtime/src/`. The compiler maintainer reviews use of the existing `ImportReader` in `packages/tools/src/precompile_check_run.zig`.

[D-022](../decisions.md#d-022-zttp-serve-refuses-what-zttp-check-refuses) records the separate startup reads. Watch already shares its entry bytes. Imported files can still be read again when the runtime loads a generation.

Use the current full CLI check, with the same source identity, project policy, required properties, and SQL schema. The checked candidate owns the entry path and bytes and the exact bytes of its transitive local imports. Key imports by the resolved paths from the existing resolver. Route repeated reads through the candidate and preserve the existing traversals.

Pass the accepted candidate through the existing execution specification to the server, fixture runner, or replay. The pool keeps its source bytes for as long as it can create a runtime from that generation. The server keeps previous bytes while an in-flight request can use them. A runtime import outside the checked candidate refuses that candidate.

A reload builds and checks a new candidate before it replaces the current one. Preserve the prepared evaluation path for `-e` and the existing embedded and appended artifact paths.

**Acceptance.** Add a failing public-entry regression before the fix. Use a deterministic change between source checking and loading, with distinct literal response bodies. Cover entry and imported file changes. Assert that an unchecked body never appears. A valid reload changes `old` to `new`. A refused reload retains `old` and reports the same diagnostic as `zttp check`.

Pin the existing file, inline, and `-e` verdicts. Test fixture and replay execution with an import. Preserve paths in diagnostics and use existing source limits. After the behavior passes, record the strengthened rule in D-022. If public claims change, check the matching website wording through its normal verification route.

**Checks.** `zig build test-precompile` if its reader changes, plus `zig build test-cli`, `zig build test-server`, `zig build test-zruntime`, and `zig build smoke-v1`.

### U4. Exercise packaged proof acceptance

**Owner and files.** The runtime maintainer uses the guarded dependency in `scripts/smoke-v1.sh` and extends that route with the refusal. The artifact helpers are in `packages/runtime/src/build_command.zig` and `self_extract.zig`. If they have no existing runner for the refused fixture, wire a fixture-only Zig writer through `build/smoke.zig`. The proof checker owner reviews the boundary.

Keep the checked guard in a local dependency. Use the same packaged startup path for the accepted case and a test fixture with a missing certificate. The existing payload writer accepts an absent certificate. The runtime must refuse it at acceptance. Use the existing artifact construction API from a test. Keep semantic acceptance separate from the optional signed receipt.

**Acceptance.** The accepted unsigned artifact reports `Proof accepted:` and returns HTTP `200` with body `present`. The disallowed request returns HTTP `500`. The paired refused artifact exits `1` before it listens. It reports acceptance stage `decode` and reason `missing_required_section`. These startup expectations come from the current source. Confirm them against the test process.

**Checks.** `zig build smoke-v1` and `zig build test-server`. Keep the existing kernel suites in their normal aggregate route.

### U5. Repair one recurring Expert veto

**Owner and files.** The Expert maintainer starts with `packages/pi/src/ledger.zig` and the [ledger command](../cli.md#deploy-and-proof-receipts). Use the existing candidate repair in `packages/pi/src/loop.zig` and its validators. Place the scripted case with the existing stand-in tests.

Use aggregate local `zttp ledger stats --json` from an owner-selected workspace. Record session count and the per-code `model_retry` and `exhausted` counts. Use the retry count to select one source shape with a reproducible, semantics-preserving repair. Session summaries can omit outcomes, so the counts guide selection and do not measure savings.

The checked-in `ZTS612` seed exercises chained ternaries through the model retry path. If the tally selects it, use the existing statement repair in `packages/pi/src/tools/repair_apply.zig`. Fold the change into the scheduled statement repair unit. Its existing dependencies include the close of the Foundation reset and the Wave 2 owner decision.

If telemetry or the reproducible shape is absent, record the missing input. Leave this unit pending and keep the current repair behavior.

Freeze the same initial workspace, draft, policy, provider script, and approval decision for both runs. Add one narrow repair case to the existing path. The existing verifier and approval step still control publication. Ambiguous or incomplete evidence keeps the current retry path. Record the exact repair identifier and final file bytes.

**Acceptance.** The selected scripted case reports one `model_retry` on the baseline. The candidate reports zero `model_retry` and one `compiler_repaired` for that rejection. The applied handler passes the existing checks and the receipt names the repair. An ambiguous case keeps the existing refusal or retry. An unapproved edit leaves the workspace unchanged.

**Checks.** `zig build test-standin`, `zig build test-expert-app`, and `zig build test-cli`. Keep the frozen evidence record in compare mode. If the existing replay diverges, apply [D-012](../decisions.md#d-012-model-visible-changes-wait-for-one-batched-re-record-window) and the [post-reset schedule](2026-11-29-post-reset-priorities.md). A scripted result establishes the effect for that case.

### U6. Review duplicate verification checks

**Owner and files.** The verification maintainer compares `build.zig`, `build/step_coverage.zig`, `tooling/verification_routes.zig`, and `agents.json` with [the repository test map](../internals/testing.md).

Start with the seven-import allocation test in `packages/tools/src/precompile_check_tests.zig`. Process samples from one aggregate run showed four test binaries executing this case. Compare the executable command, test root, features, fixtures, mode, and assertions. A separate focused entry point can still help diagnostics even when the aggregate reaches its work.

The source review identified no exact replacement. For any candidate with identical behavior, show which retained route detects every failure the candidate detects. Check nonempty input and direct process exit status.

The standalone `test-zruntime` and `smoke-v1` routes cover different behavior from aggregate `test`. The release-only `smoke-getting-started` covers the documented first-run flow. Keep those routes. If no candidate qualifies, record the coverage differences.

**Acceptance.** The task census accounts for each retained or removed route. A negative probe still fails through the retained route, and its accepted control passes. Any removed route and its metadata update land in the same commit.

**Checks.** `zig build test-step-coverage`, `zig build check-spine`, `zig build test`, and `bash scripts/verify.sh`. For changes to release route metadata, also run `zig build release-check -- --json`.

## Verification Contract

Use the unfiltered named gates. Capture the revision, command, exit status, and expected and observed public results for each unit. A focused gate checks its named behavior. The full local route also runs the standalone runtime and smoke checks.

Run the smallest end-to-end case before the full inventory. Keep test fixtures and expected values stable during comparison. Check any changed gate with one accepted control and one refusal that fails for the expected reason. Avoid external model calls during local verification.

The owner of each unit runs the path brief before editing and checks the named area rules. The maintainer runs the full local verifier for the integrated code. A second reviewer checks the source, artifact, and repair publication boundaries against the recorded results.

## Definition of Done

1. The Foundation reset baseline covers the current compiler outputs, and the shared driver preserves them.
2. A source generation serves only bytes covered by its full CLI check.
3. The packaged guard fixture proves both acceptance at startup and refusal before serving.
4. One eligible Expert case proves the paired retry reduction. This requirement remains open until the measurement supports an eligible case and the replay proves the result.
5. Each verification deletion has a retained failure check, or the audit records why every scoped candidate stays.
6. The maintainer records each gate result at its commit. The plan owner records any evidence limit that affects the conclusion.

**First action.** The ZTTP maintainer reviews the Foundation reset differential baseline design with the project owner.
