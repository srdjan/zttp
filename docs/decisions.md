# Decisions

This ledger records structural decisions and product refusals that still govern the repository.

Read this ledger before you propose a structural change. Add a superseding entry when a decision changes.

## Repository tooling

### D-001 The agent spine uses native Zig tooling

- Status: standing
- Decided: 2026-10-14
- Binds: agents.json, build, tooling, scripts
- Gate: zig build check-spine

The accepted plan selected the native port. This choice keeps repository tooling on the existing Zig build graph.

## Product scope

### D-002 M5 agent handlers stay stopped

- Status: standing
- Decided: 2026-10-11
- Binds: docs/roadmap.md, packages/pi
- Gate: none

The owner accepted decision 3 from plan 005. That decision stopped M5 and removed the agent-handler runtime product.

### D-003 The stdin JSON agent surface stays and RPC mode stays removed

- Status: standing
- Decided: 2026-10-11
- Binds: advisor-plans/005-feature-removal-rebase.md, packages/pi, packages/tools
- Gate: none

The owner accepted decision 7 from plan 005. The external JSON surface retains the deterministic client path without RPC mode.

## Runtime architecture

### D-004 The interpreter is the only execution path

- Status: standing
- Decided: 2026-07-29
- Binds: packages/zts, packages/runtime, docs/internals/architecture.md
- Gate: none

Measurements showed that the tiered JIT did not compile on the request path. Commit `b768385e` removed the remaining tier on this date.

### D-005 The acceptance kernel stays independent and remains a leaf

- Status: standing
- Decided: 2026-08-31
- Binds: packages/proof-checker, packages/runtime, tooling/zts_graph_gate.zig
- Gate: zig build test-proof-checker-purity

The consumer must derive its verdict without producer authority. Commit `f2ecf5f3` added the independent kernel on this date. The leaf check moved from `scripts/check-proof-checker.sh` to the native graph gate (`zts-graph-gate kernel-leaf`, in `tooling/kernel_leaf_gate.zig`) on 2026-10-25, under the same step.

## Analyzer compatibility

### D-006 CHECK retains its separate imported-file traversals

- Status: standing
- Decided: 2026-10-13
- Binds: packages/tools/src/precompile.zig, packages/tools/src/precompile_check_run.zig, packages/tools/src/precompile_imports.zig, packages/zts/src/path_generator.zig
- Gate: zig build test-precompile

The imported flow and fault traversals have different stopping rules. Their reader paths, calls, order, and revision selection remain compatibility inputs.

Owner amendment, 2026-10-20: relative imports without a file extension resolve
to `.ts` using the compiler's pure path-selection rule. This narrowly extends
previously unresolved extensionless imports; already explicit paths remain
unchanged. Resolution uses no filesystem existence probes. The selected path
is read through the caller's revision reader, and flow and fault retain their
separate traversals, read order, repeated reads, and revision selection.

Amendment, 2026-11-01, for check parity: `zttp check` of a handler with file
imports takes its flow and effect inputs from the module graph of D-018, and
the imported flow traversal is removed. The graph reads each module once through
the caller's revision reader. The imported fault traversal stays, with its own
reads and stopping rules, so the fault scan reads a file again after the graph.
The statements above about a separate flow traversal are now history.

### D-007 Persistent reads carry unknown provenance

- Status: standing
- Decided: 2026-09-08
- Binds: packages/zttp-sdk/src/binding.zig, packages/modules, packages/zts/src/flow_checker.zig, packages/zts/src/flow_interp.zig
- Gate: zig build test-zts

A persistent read returns data from a separate write. Commit `f87f97aa` added the `unknown` binding rule on this date.

## Withdrawn findings

### D-008 Automatic semicolon repair stays withdrawn

- Status: standing
- Decided: 2026-10-10
- Binds: packages/tools/src/canonicalize.zig, docs/solutions/tooling-decisions/withdrawn-semicolon-repair.md
- Gate: none

The former repair mapped stripped positions onto original source. Commit `da7b7ddf` removed the unsafe repair on this date.

## Release process

### D-009 Releases are verified and built locally

- Status: standing
- Decided: 2026-10-18
- Binds: scripts/release.sh, tooling/repo_gate.zig, tooling/release_check.zig, build/step_coverage.zig
- Gate: zig build test-release-workflow

GitHub's macOS runner hit the 30-minute job limit in the v0.22.3 release run. The verifier step ran 29m45s before cancellation.

The owner now verifies, builds, smoke-tests, and publishes each release with `scripts/release.sh` on an Apple Silicon Mac. Linux runs inside Apple's `container` CLI.

Three choices follow from this. First (D9), releases publish no Intel macOS binary (`x86_64-macos-none`). Second (D12), `.github/workflows/ci.yml` and `.github/workflows/release.yml` are deleted, so no workflow builds or tests the repository. Third (D13), `proof-gate.yml` moves to `docs/examples/proof-gate.yml`, because `docs/proofs-and-receipts.md` documents it as a template that users copy. No workflow runs in this repository.

Fourth (D14), the Linux gate runs `scripts/verify.sh --release` in a native arm64 container. The first local run of the gate under Rosetta failed 28 compile steps. Rosetta refuses the `translate-c` helper that Zig 0.16 builds with its x86_64 backend ("bss_size overflow"). Only the Rosetta smoke test of the shipped tarball checks x86_64 Linux. That smoke test cannot catch a crash that occurs only in x86_64 Debug builds, such as the 0.22.2 crash.

## Analyzer structure

### D-010 Tests use the production parse mode

- Status: standing
- Decided: 2026-10-25
- Binds: packages/zts/src/parser/parse.zig, packages/zts/src/typed_frontend_tests.zig
- Gate: zig build test-zts

Typed analyzer tests parse through `JsParser.initAdmission(allocator, type_allocator, source, .compile)`, the mode that every typed source takes in production. Before the 2026-10-25 reset, 199 test sites used a typed mode without admission. That mode proved behavior that no user runs. The reset moved those tests to the production mode, ruled each changed expectation, and deleted `JsParser.initTyped`. A new test does not add a parse mode that production does not use.

### D-011 Each analyzer fact has one producer

- Status: standing
- Decided: 2026-10-25
- Binds: packages/zts/src/pipeline.zig, packages/zts/src/type_syntax_lowering.zig, packages/zts/src/diagnostic_projection.zig, packages/zts/src/contract_types.zig
- Gate: zig build test-contract-golden

The reset removed second copies that could drift. `ModuleAnalysisSession.extractContract` runs the selected flow pass and applies its properties to the contract, so no caller applies flow results in a second step. A standalone type text goes through `type_syntax_lowering.parseTypeText`, the grammar of authored source, and the type pool holds no second parser. Callers render the bool, flow, verifier, strict, and type diagnostics through `diagnostic_projection.writeAll`: these five checkers have no formatter. Every list that names a `HandlerProperties` field calls `HandlerProperties.coverageProblem` or `namesCoverageProblem`, so a new property fails the build until each list decides. `zig build test-diagnostic-corpus` holds the diagnostic output.

## Model-visible output

### D-012 Model-visible changes wait for one batched re-record window

- Status: standing
- Decided: 2026-10-25
- Binds: packages/pi/src/prompts, packages/pi/src/eval/simulator/testdata, policy-hash.txt, docs/evidence.json
- Gate: zig build test-expert-app

A change to a prompt, a seed, a tool output, or a wire byte moves the corpus identity and the recorded cassettes. It forces a paid DeepSeek re-record. The reset therefore stays offline: each phase proves that no golden, cassette, pin, or published evidence file moved. A change that would move one is recorded and held for one later re-record window, and no phase regenerates a golden to make a gate pass. This is Decision 2 of the reset plan, option (a), which the owner chose on 2026-10-25.

Clarification, 2026-11-03: the gate of this decision is the offline replay in `test-expert-app`. A unit may update a `.diag` golden under `tests/corpus/check/bad` or an R7c census count in `packages/pi/src/tools/common.zig` when the replay holds and the new diagnostic is true. The unit's record lists each such change. A change that makes the replay diverge still waits for the re-record window. The owner chose option (a) of Decision 1 of the [member access plan](plans/2026-11-03-member-access-and-dict-types-plan.md) on 2026-11-03.

## Runtime isolation

### D-013 The rate-limit store is the one shared state between requests

- Status: standing
- Decided: 2026-10-26
- Binds: packages/runtime/src/runtime_pool.zig, packages/runtime/src/handler_instance.zig, packages/modules/src/data/ratelimit.zig, AGENTS.md
- Gate: zig build test-server

Each runtime kept its own `zttp:ratelimit` counters, so a pool of N runtimes admitted about N times the configured limit, and each recycle reset the counters. The owner chose Decision 18 option (a) of the release fixes plan on 2026-10-26. Each `HandlerPool` now owns one `RateStore`, and every runtime of that pool uses it. This store is the one permitted exception to request isolation. It holds integer counters keyed by strings and never a JS value. Every access holds its mutex. The pool frees the store after its last runtime. The counters survive live reload and recycle. Two processes do not share them. `zttp:cache` stays per runtime.

### D-014 A literal env name is secret unless the policy lists it in env.public

- Status: standing
- Decided: 2026-10-26
- Binds: packages/zts/src/handler_policy.zig, packages/zts/src/flow_interp.zig, packages/modules/src/platform/env.zig
- Gate: zig build test-zts

The flow analysis gave `env("NAME")` the label `config` when the literal `NAME` held none of eight substrings (SECRET, PASSWORD, PASSWD, KEY, TOKEN, PRIVATE, CREDENTIAL, AUTH). A response that carried `env("DATABASE_URL")` or `env("STRIPE_SK")` then proved `no_secret_leakage`, although the binding declares every env result secret. The owner chose D3(a) of the soundness plan, with D7(a) and D8(a), and Decisions 22(a) and 25(a) on 2026-10-26. The result of `env` from `zttp:env` is `config` only when the policy file lists the exact literal name (case sensitive) in `env.public`. A name that is not a literal keeps the declared `secret` label, and so does every name when no policy is read. `public` is analysis only: it needs `env.allow`, there is no subset rule between the two lists, the runtime policy does not carry it, and a non-empty list is disclosed in the contract `env` object. `public` is the author's claim and the analyzer does not check it. The change moves `flow_analyzer_version` from 7 to 8 and the policy hash, so it waits for the batched re-record window of D-012. The sibling change to `mask` shares the version bump and records its own decision.

### D-015 mask declassifies only an integer literal bound of 4 or less on an unmodified source value

- Status: standing
- Decided: 2026-10-26
- Binds: packages/zttp-sdk/src/binding.zig, packages/modules/src/platform/text.zig, packages/zts/src/flow_interp.zig
- Gate: zig build test-flow-census

The analyzer treated every numeric literal bound of `mask(text, visible)` as declassifying and accepted an omitted bound. `mask(secret, 39)` on a 40-byte secret then proved `no_secret_leakage` although it reveals 39 bytes, and four bounded calls over slices of one secret revealed all of it. The owner chose D4(a) and Decision 24(a) of the soundness plan, with Decisions 22(a) and 25(a), on 2026-10-26. A binding that declares `declassify_bound_arg` also declares `declassify_bound_max`, and `mask` declares `mask_visible_max`, which is 4. The declassification holds only when the bound is an integer literal from 0 to that ceiling and every other argument is an unmodified source value. An omitted bound, a float, a negative number, or a larger number keeps the labels. A value is an unmodified source value when the interpreter marks it `source_exact`: the result of `env` from `zttp:env`, the `authorization` header, or a plain copy of one. A join keeps the mark only when both sides hold it, and every operation that builds a new value drops it. The runtime default of 4 bytes for an omitted bound does not change. The change shares the flow analyzer version 8 of D-014, adds no policy field, and waits for the batched re-record window of D-012.

## Source admission

### D-016 Every source file and every -e source passes admission

- Status: standing
- Decided: 2026-10-30
- Binds: packages/zts/src/modules/internal/module_graph.zig, packages/tools/src/module_graph_record.zig, packages/runtime/src/cli_shared.zig, packages/runtime/src/runtime_cli.zig, packages/zts/src/compiler.zig, packages/runtime/src/handler_instance.zig, packages/zts/src/kernel_identity.zig, packages/zts/src/source_frontend.zig
- Gate: zig build test-precompile

A `.ts` file that admission refused used to run through the untyped parser. The module graph and the module record printed "TypeScript strip failed" and then kept the file. A dependency with a trailing `/* open` answered HTTP 200 under `serve`, and 16 other refused forms reported a second and less exact message. The same fallback kept `-e` source that admission refused. The owner chose Decision 4, option (a), of the reset plan on 2026-10-30. A file and an `-e` source now pass admission, or they fail at start with the admission message. `SourceProfile`, `extractVirtualContract`, `compileWithOptions`, the `.virtual_javascript` arms of the check and compile tools, and the untyped branch of the expert effects tool are deleted. A virtual path such as `<eval>` is the identity of prepared evaluation and is not a file route.

Two entries keep the untyped parser, each for a reason that is not a source file. `JsParser.initExpression` parses one expression for `kernel_identity`. `JsParser.initSourceObserver` is the admission observer itself. A new raw entry needs a superseding entry here.

### D-017 Stored user data keeps a reader after its writer leaves

- Status: standing
- Decided: 2026-10-30
- Binds: packages/runtime/src/proof_ledger.zig, packages/runtime/src/cli_auth.zig, packages/pi/src/session/reconstructor.zig, packages/zts/src/contract_json_parser.zig
- Gate: zig build test-cli

A file on a user machine outlives the binary that wrote it. The owner chose Decisions 5, 6, 8, and 10 of the legacy removal plan on 2026-10-30. Those decisions removed writers and payload types, and each one keeps the smallest reader that stops a failure or a stranded secret.

`parseLine` refuses an unknown ledger kind, so `kind=perf` and `kind=equivalence` stay in `EventKind` as opaque rows. Without them, `zttp proofs list` fails for a project that holds one such row. `zttp auth revoke claude` and `zttp auth revoke openai` stay, because a stored key has no other way off the disk. A journal line that holds `body` still loads. A contract that holds the scalar response keys still parses, and the parser ignores them. A reader here leaves only with a superseding entry.

## Module graph proofs

### D-018 A handler with file imports gets one certificate over a folded proof IR

- Status: standing
- Decided: 2026-11-01
- Binds: packages/zts/src/proof_ir.zig, packages/tools/src/precompile.zig, packages/tools/src/precompile_contract.zig, packages/tools/src/precompile_graph_check.zig, packages/tools/src/precompile_check_run.zig, packages/runtime/src/proof_certificate.zig
- Gate: zig build test-proof-ratchet

Before this decision, `zttp compile`, `zttp build`, and `zttp deploy` refused a handler with file imports, because the compiler built no certificate for one. The multi-module path also skipped most checks of the single-module path. The owner chose option (a) for Decisions 1 to 6 of the module graph certificates plan on 2026-11-01.

Decision 1 (a): the build refuses a graph in which a top-level binding is ambiguous. The refusal covers two modules that bind one value name, a built-in name, a dependency that binds `handler`, and a named import with no matching export. Codegen does not change. `zttp serve` refuses the same graph, which is a deliberate change.

Decision 2 (a): the build folds every module into one proof IR. The entry root stays node 0, and each dependency root becomes a `function` node. `packages/proof-checker` does not change. The certificate does not establish that the IR covers every module. That coverage is the word of the producer, as it is for a single-module certificate.

Decision 3 (a): the build runs every check on every module, except ZTS061. A dependency may export a raw built-in type, because no certificate property depends on that rule. The build also types each file import from the export of the target module.

Decision 4 (a): this supersedes the line of the P7 specification that merged multi-module contracts omit flow claims. A build runs FlowInterp over the modules of the graph, each module once, in load order. FlowInterp does not change, so the flow facts keep one producer, as D-011 requires.

Decision 5 (a): `zttp check` does not change, except that every top-level function is a root for the state checks. Until unit G8 of the plan, the build is the stricter gate, and `zttp build` refuses some handlers that `zttp check` passes. D-012 freezes the output of `zttp check`, and G8 waits for a re-record window.

Check parity, 2026-11-01: the owner opened that window, and the [check parity plan](plans/2026-11-01-check-parity-plan.md) closes Decision 5. `zttp check` calls the graph checks and the contract merge of the build, so one implementation serves both. A diagnostic in a dependency keeps its code and names the dependency in `file`. ZTS063 `module_link_refused` and ZTS064 `file_import_untyped` name the refusals that no checker reports. `zttp check` folds the proof evidence, so the Result limit refuses there too. `GraphResultsNotProved` stays build-only, because no source reached it in 11 probes.

## Handler API

### D-019 Response headers are a record of string members, and the server owns the reserved names

- Status: standing
- Decided: 2026-11-10
- Binds: packages/zts/src/type_checker.zig, packages/zts/src/flow_checker.zig, packages/zts/src/header_names.zig, docs/roadmap.md
- Gate: none

On 2026-11-10 the owner chose option (b) of Decision 5 of the [receipt archive plan](plans/2026-11-10-receipt-archive-and-schema-input-plan.md): header support waits for the next re-record of the codegen corpus, because it moves the policy hash. The [Wave 2 window plan](plans/2026-12-21-wave-2-window.md) delivers it, with the shape that the owner chose in its Decision 18 (a) on 2026-12-21.

The init of `Response.json`, `text`, `html`, and `rawJson` accepts `headers`. Its type must resolve to a record of required `string` members. `zts check` refuses, with ZTS203, an unresolved type, a `Dict`, an optional or non-string member, a name that is not an HTTP token, two names that differ only in case, a literal value with CR, LF, or NUL, and a reserved name. `header_names.isReserved` is the one list of reserved names: `content-type`, `content-length`, `connection`, `transfer-encoding`, `keep-alive`, `upgrade`, `te`, `trailer`, and the prefixes `proxy-`, `zttp-`, and `x-zttp-`. The server drops a reserved handler header, and the helper refuses one at run time, so a value that width subtyping widened cannot set it.

The flow analysis treats the whole `headers` value as response content, so a secret in a header is a leak (ZTS400). `flow_analyzer_version` moves from 11 to 12, which moves the policy hash and breaks the corpus replay until the re-record of that plan.

## Expert

### D-020 Required proof properties live in zttp.json and the expert enforces them

- Status: superseded
- Decided: 2026-11-14
- Binds: packages/pi/src/aggregate_proof.zig, packages/tools/src/project_config.zig, docs/user-guide.md
- Gate: zig build test-expert-app
- Superseded-by: D-021

A project pins proof properties in `zttp.json` under `requiredProperties`, for example `["state_isolated", "cost_bounded"]`. The expert proof in `packages/pi/src/aggregate_proof.zig` enforces the pin as a host rejection with the code `required_property_lost`. The rejection comes after the diagnostic comparison and applies in every approval mode, including `--yes`. The owner chose option (a) of Decision 11 of the [expert contract card plan](plans/2026-11-14-expert-contract-card-plan.md) on 2026-11-14.

The rule is absolute. The candidate must prove each named property, whatever the baseline proves. When the baseline already lacks a property, every change set is refused until a candidate proves it again or the developer removes the name. A name outside `v1_spec_names` and a missing property result are refused too.

It is an expert rule only. `zttp check`, `zttp dev`, `zttp build`, and `zttp deploy` do not read the key. The model cannot edit `zttp.json`, because a change set holds `.ts` files only. The rejection is a string in `aggregate_proof.zig`: no catalog, hash, persona, tool, or recorded cassette includes it, so D-012 does not bind it, and the model sees the text only in a project that has the key.

The capability policy file is not the place. A new policy section needs a new diagnostic, which moves the catalog hash and the policy hash and forces a corpus re-record. A typo in a policy section makes the policy parse fail, and the check then reports the same ZTS000 on both sides. An older zttp refuses a policy file with an unknown section, but it ignores an unknown key in `zttp.json`.

### D-021 Required proof properties in zttp.json are enforced in check, build, deploy, and expert

- Status: standing
- Decided: 2026-11-29
- Binds: packages/tools/src/project_config.zig, packages/tools/src/precompile_check_run.zig, packages/tools/src/zts_cli.zig, packages/runtime/src/build_command.zig, packages/runtime/src/deploy_command.zig, packages/pi/src/aggregate_proof.zig
- Gate: zig build test-cli
- Supersedes: D-020

On 2026-11-29 the owner chose option (a) of Decision `D-P4` in [post-reset priorities](plans/2026-11-29-post-reset-priorities.md), extending `zttp.json` `requiredProperties` enforcement from `zttp expert` to `zttp check`, `zttp build`, and `zttp deploy`. Manual edits can no longer bypass project-pinned properties that `zttp expert` refuses.

The shared check lives in `packages/tools/src/project_config.zig` (`requiredPropertyProblem`) and enforces the same absolute rule over `v1_spec_names`: an unknown property name is refused before missing or undischarged properties, and projects without `requiredProperties` behave identically to before.

Checks remain outside `packages/zts/src/rule_registry.zig` and `diagnostic_catalog.zig`, so the policy hash, diagnostic catalog hash, and offline `D-012` replay (`zig build test-expert-app`) stay unchanged. `zttp check` reports a `ZTS000` error through `CheckOptions.required_properties`, while `zttp build` and `zttp deploy` refuse with `error.ProofAcceptanceFailed` before writing any artifact or ledger row.

## Serve

### D-022 zttp serve refuses what zttp check refuses

- Status: standing
- Decided: 2026-12-01
- Binds: packages/runtime/src/runtime_cli.zig, packages/runtime/src/serve_policy_analyzer.zig, packages/runtime/src/serve_policy_unavailable.zig, packages/runtime/src/live_reload.zig, packages/runtime/src/handler_instance.zig, packages/tools/src/check_context.zig, packages/runtime/src/checked_source.zig, packages/runtime/src/runtime_pool.zig, packages/runtime/src/cli_doctor.zig
- Gate: zig build smoke-v1

A probe on 2026-11-18 showed that `zttp serve` ran a handler that `zttp check` refused with ZTS629. Decision 23 (a) of the [ts-restrictions enforcement plan](plans/2026-11-15-ts-restrictions-enforcement-plan.md) kept that behavior. On 2026-12-01 the owner chose option (a) of Decisions F1d-1 to F1d-4 in the [foundation reset plan](plans/2026-11-28-foundation-reset-plan.md). This entry supersedes Decision 23 (a).

The rule has two layers. The CLI layer is the check of `zttp check`, with the same project settings. `zttp serve` runs it before it runs a file, an `-e` source, or inline source, and each `--watch` reload runs it on the new source. `zttp dev` gets the check through its serve child. Any error refuses the handler.

The runtime layer is the `HandlerInstance` load. It refuses parse, type, boolean, and strict errors in every source form and in every module of an import graph. It does not refuse flow, verify, policy, required-property, or proof-profile errors. The `zttp-runtime` template and the embedding API do not link the analyzer, so the runtime layer is their only layer. For this reason, `zttp-runtime serve` refuses a source handler and serves a self-contained build only.

A retired module now gets the unknown-module diagnostic of `zttp check`, and serve no longer prints "Source uses retired runtime authority". The runtime `JSON` object stays until a later engine pruning. Unit F5 of the same plan removes the 13 members that ZTS629 refuses.

On 2026-12-21 the owner approved ring `SI` of the [step 4 plan](plans/2026-12-20-check-and-run-read-the-same-inputs-step4.md) (Decisions 14 to 16, option (a)). The check and the runtime now use one read. The serve check reads the entry file once and captures the bytes of each local import that it reads. `zttp serve`, `zttp test`, replay, and the `--watch` start run those bytes, and each runtime of a generation builds its module graph from the captured imports only. A runtime import that the check did not read refuses the runtime build and names the path. Since 2026-12-25 the runtime layer also reads the sections of the project policy, so it accepts a computed capability that `zttp check` accepts. A `--watch` reload checks the new entry and its imports into a new set before it swaps. The watcher covers `src`, `zttp.json`, the static directory, and the policy file, or the directory of a lone handler, so an edit to an import outside them loads at the next change to a watched path or at a restart. Since 2026-12-26 the watcher does not enter a directory that `project_config.isToolDirectory` lists, such as `node_modules` or `.git`, so an import inside one loads in the same way. `zttp doctor` and `zttp test` take the settings of `zttp check`, including `requiredProperties`.
