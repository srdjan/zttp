# Wave 2 window: headers, typed holes, and the corpus, 2026-12-21

Status: revision 2, after a Fable review and a Codex astra review. The owner
approved Decisions 18 to 22 (option (a)) on 2026-12-21. On 2026-12-21 the owner chose Decision 17 (a): revise the `P8`,
`P9`, and `P11` specs of the
[post-reset priorities plan](2026-11-29-post-reset-priorities.md) against the
current code, before any dispatch. This plan replaces those three rows. The
plan DAG ring is `W2`. Next-steps Decision 2 (a) put `P8`, `P9`, and `P11` in
this window and left `P10` out. Decision 3 (a) deletes two REPL-only tools.

## Findings

Three read-only research agents traced the source at `0a0f6e13`. The lead read
each load-bearing site again (marked "lead"), Codex astra checked each claim,
and Fable attacked the design. Probe files: `~/.handoffs/ZTTP/p8-probe/`.
Reviews: `~/.handoffs/ZTTP/w2-codex-review.md` and the Fable report in the
session record.

### P8: Response headers

1. The type checker refuses every Response init member except `status` with
   ZTS203 (`type_checker.zig` `checkResponseInit` and
   `firstResponseInitFault`). Lead probes: a `headers` init member gets ZTS203,
   a plain object returned as `Response` gets ZTS204, and a write to
   `res.headers[...]` gets ZTS201. A handler cannot set a custom header.
   `Response.redirect` sets `Location` itself.
2. The status rule belongs to `literal_node.zig` after OF-U4. Its
   `optionsStatus` skips the keys other than `status`, so a `headers` member
   does not change the status rule.
3. The runtime already sends every enumerable string member of a Response
   `headers` object (`handler_instance.zig` `extractResponseInternal`). The
   helpers `json`, `text`, `html`, and `rawJson` read only `init.status`
   (`zts/src/http.zig` `statusFromInitObject`). `runtime_natives.zig`
   `validateHeaderPair` checks a token name and refuses CR, LF, and NUL.
4. Record assignability is width subtyping. A literal with an extra member is
   refused (ZTS200 or ZTS203), but a typed value passes through a narrower
   declared type (lead probe `width4.ts`, rc=0). After P8 a `headers` value
   can therefore carry a member that its static type does not show, and the
   runtime would copy it.
5. The server drops a handler `Content-Length`, `Connection`, and
   `Transfer-Encoding` and writes its own framing. It can append `Zttp-Proofs`
   and `Zttp-Attest` (lead: `server_response.zig`). A cache hit adds
   `X-Zttp-Proof-Cache`. `zttp verify <url>` reads the first `Zttp-Attest`
   and checks its document digest. A handler header cannot forge a signature,
   but a handler `Zttp-Attest` can come first (probable; a serve probe with a
   handler header of that name confirms it).
6. Flow `makeResponse` drops init `headers` (lead: `flow_interp.zig`, the
   comment after the redirect `Location` write). `observeResponse` already
   sends body, status, and headers to the response sink, and a nondeterministic
   value there clears `deterministic`. `flow_analyzer_version` is 11 (lead:
   `flow_checker.zig`). D-019 says "10 to 11", which is out of date.
7. The policy hash includes `flow_analyzer_version` and the rule text. The
   model sees it through the `pi_repair_plan` output, so a version move forces
   a re-record. ZTS400 says "body or header". ZTS401 (a warning) says "body",
   and both flow messages say "response body".
8. The proof cache keys on method and URL only (lead:
   `proof_adapter.zig` `shouldCache`). It skips a request that carries
   `authorization`, `proxy-authorization`, or `cookie`, and a response with
   `Set-Cookie`, a non-empty `Vary`, or a no-store, private, or no-cache
   `Cache-Control`. A handler that echoes a request `Origin` into
   `access-control-allow-origin` would serve the first caller's origin to
   every caller. The same is probable today for a body that echoes another
   request header; a self-contained build probe with two requests that differ
   in that header confirms it.
9. `zttp test` fixtures can assert response headers (subset match, names
   case-insensitive), and an inline test in `test_runner.zig` does. No example
   fixture does.

### P9: typed holes

1. `hole()` is a global builtin typed `never`. At run time it answers 501.
   An alias `const h = hole` is refused (ZTS600, lead probe).
2. `expectedTypeForHole` (lead: `contract_builder.zig`) returns the declared
   return type of the first enclosing function for every position, or
   `"unknown"` when no signature is found. A hole in a `const x: T = hole()`
   initializer gets the function return type, not `T`. `contract_types.zig`
   promises `"unknown"` when the context gives no type. The type checker has
   no single site that knows the expected type of each position.
3. No check refuses a `hole()`: not `aggregate_proof.prove`, not `zttp check`
   (holes appear only in the `--json` `holes` array), not `zttp build` or
   `zttp deploy`. A signed build can therefore carry a route that answers 501.
   `prove` sees holes only in part: a merged contract omits the holes of the
   dependency contracts, and `prove` skips some reachable files.
4. The stand-in gate for `two-holes` commits a file that still holds one hole
   after its first turn. A veto that refuses every hole breaks that gate and
   the one-fill-per-turn persona rule. That rule exists because two fills in
   one turn did not compose
   (`docs/solutions/logic-errors/two-hole-fills-in-one-turn-do-not-compose.md`).
5. `zts_expert_fill_hole` takes one site, reads the file from disk, splices in
   memory, and returns a proposal (`applied: false`). Its verdict comes from
   `edit_simulate.simulate`. No measurement shows a turn cost of the
   one-fill-per-turn rule. Two corpus prompts describe several holes where the
   seed has one (`expert_codegen_record.zig`, the second and fourth hole
   cases).
6. `expert_workflow.zig` classifies the request and adds a note. It emits no
   skeleton. No telemetry ties a retry to a hole.

### P11: the corpus

1. The record corpus has 13 cases: 9 whole-file cases and 4 hole cases with
   one hole each. It trips 4 of the 57 registry rules (ZTS400, ZTS502,
   ZTS610, ZTS611).
2. The planned single re-record already happened early: OF-RR re-recorded all
   13 cases at `4c4d4f80` (Decisions 12 (a) and 13 (a)).
3. The `S3b` clause is moot. `S3a` and `S3b` are done, and the owner kept the 8
   opcodes (choice A7 option 1).
4. Three measures of reach exist: the registry rules (the expert evidence and
   the stand-in accounting), the catalog codes (`test-diagnostic-corpus`),
   and the constructed variants (`test-diagnostic-producers`).

### Decision 3 and a ring SI gap

1. `zts_expert_ast_rewrite` is `local_only`, and `workspace_gen_tests` has the
   `write_workspace` effect. Neither can reach the model (lead:
   `registry/tool.zig` `allowedOn`). Their deletion should move no hash that
   the replay checks. One offline replay confirms it.
2. `zts_expert_ast_rewrite` is the only caller of
   `repair_apply.applyStatementIntent`, a thin wrapper.
   `canonicalize.applyStatementIntent` keeps its own tests.
3. Ring SI made the expert checks use the settings of `zttp check`, but
   `edit_simulate.simulate` still omits `requiredProperties`. Its callers are
   `zts_expert_fill_hole`, `pi_apply_repair_plan`,
   `canonicalize.simulateRepairs`, and `agent_protocol_simulate`. The SI-U4
   record ("every expert check") was therefore wrong. `CheckContext.load`
   has no `stop_at_dir` bound, which `edit_simulate` keeps.

## Target

A handler sets a response header through a typed Response init. The flow
analysis treats each header value as response content, and no handler can set
a header that the server or the response helper owns. A hole frame reports the
type of its position when the position states one. The veto refuses a change
set that adds a hole, and a build refuses a handler that still holds one. The
record corpus covers headers and a two-hole fill, and one re-record closes the
window.

## Units

Green units come first, so the replay stays red for the shortest time. A green
unit runs `bash scripts/verify.sh` on an empty cache, and the replay must stay
green. The replay is red by plan from W2-P8b until the owner re-records in
W2-P11c.

The red-window rule: after W2-P8b commits, the lead saves the failed step
names and failed test names of an unfiltered `zig build test` on an empty
cache to `~/.handoffs/ZTTP/w2-red-baseline.txt`. Each later red unit compares
its own unfiltered run with that file and reports the exact difference. A
failure outside the replay stops the unit. Each red unit also runs the later
`verify.sh` routes one at a time, as ring OF did.

| Unit | Owner | Budget | Needs | Replay | Work |
|---|---|---|---|---|---|
| SI-U6 | Sonnet | 60 calls | none | green | `edit_simulate` uses the check settings |
| W2-D3 | `zts_expert_ast_rewrite` and `workspace_gen_tests` are deleted, with their registry rows, the `authoring` bundle, `repair_apply.applyStatementIntent`, and `StatementKind`; a vacuous writer loop in an `app.zig` test is deleted, and `registry.zig` "the model surface rejects workspace writers" keeps the rule; `canonicalize.applyStatementIntent` now has no production caller and stays for P10; 989 lines deleted; the replay is unchanged and the policy hash is still `3174dcd8`; about 36 calls | `8e7c4a8a` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
| W2-D3 | Sonnet | 40 calls | none | green | Delete the two REPL-only tools |
| W2-P8a | Sonnet | 60 calls | none | green | One reserved-header predicate; the server drops reserved handler headers |
| W2-P9a1 | Sonnet | 80 calls | none | green | The veto and the build refuse holes |
| W2-P11a | Lead | design | none | green | The corpus case list, approved by the owner |
| W2-P8b | Sonnet | 200 calls | W2-P8a, W2-P11a | red | Response init headers in the checker, flow, and runtime |
| W2-P9a2 | Sonnet | 60 calls | W2-P8b | red | Hole frames report the type of their position |
| W2-P11b | Sonnet | 80 calls | W2-P9a2 | red | The corpus cases of W2-P11a |
| W2-P11c | Owner | re-record | W2-P11b | green | One DeepSeek re-record and the evidence publish |
| W2-DOC | Lead | docs | W2-P11c | green | Website and changelog |

W2-P9a2 needs W2-P8b only because both units can edit `type_checker.zig`.
Budgets: SI-U4 used 48 calls for a similar settings change, and OF-U4 used 151
calls for a checker rule with its pins. The other budgets are not measured.

### SI-U6: `edit_simulate` uses the check settings

- `CheckContext` gains a bounded load that takes `stop_at_dir`.
  `edit_simulate.simulate` takes its schema, policy, and `requiredProperties`
  from it. A caller that passes a schema and a policy keeps its override.
- Test first. The verdict counts only new violations, so the fill must cause
  the loss. Fixture: `requiredProperties` `["read_only"]`, and a handler that
  declares only `cost_bounded` and holds one `hole()`. A `zts_expert_fill_hole`
  fill that calls `cacheSet` must get the ZTS000 refusal. It must fail before
  the fix.

### W2-D3: delete the two REPL-only tools

- Delete `zts_expert_ast_rewrite.zig` and `gen_tests.zig`, their registry rows,
  the `authoring` bundle if it is left empty, and the test rows that expect
  their names. Delete `repair_apply.applyStatementIntent` and its kind type if
  nothing else calls them. `P10` adds the wrapper again if it needs it.
- Update the comments and docs that name the tools. The `zttp gen-tests`
  command stays.
- The green replay confirms finding 1 of Decision 3.

### W2-P8a: one reserved-header predicate; the server drops reserved handler headers

- One `pub` predicate in `packages/zts` answers whether a header name is
  reserved (Decision 18), case-insensitive. The server, the checker (W2-P8b),
  and the runtime copy (W2-P8b) use it.
- `server_response.zig` drops a handler header whose name starts with `zttp-`
  or `x-zttp-`, beside the framing names that it already drops. It keeps the
  helper `Content-Type` and the headers that the server writes itself.
- The proof cache does not store a response that carries a header other than
  the helper's own (Decision 22). No handler can set one yet, so this changes
  nothing that a user sees until W2-P8b.
- Tests: the server test that builds a response (`server.zig`) shows that a
  handler `Zttp-Attest` does not reach the wire, and a proof cache test shows
  that a response with an extra header is not stored.
- The lead runs the cache probe of P8 finding 8 and reports the result.

### W2-P9a1: the veto and the build refuse holes

- The contract or the check result exposes the `hole()` count of each file
  before the contracts merge. `aggregate_proof.prove` refuses a change set in
  which the hole count of any file grows (Decision 19). Filling one of two
  holes passes. A moved or renamed hole is refused, which is safe.
- `zttp build`, `zttp deploy`, and `zttp compile` refuse a handler that holds a
  `hole()` in any module of the import graph. The refusal takes the form of
  the `requiredProperties` refusal in `runBuild` (an "Aborted:" message and
  no binary) and names each site. They share `buildArtifact`. `zttp check` and
  `zttp serve` still accept a hole.
- Tests first: a veto test for an added hole, a smoke-v1 build refusal, and a
  build refusal for a hole in an imported module.

### W2-P11a: the corpus case list (lead)

- The lead writes the case list, and the owner approves it before W2-P8b,
  because it fixes the header shapes and hole positions that the later units
  support. It gives the DeepSeek turn count of each case, measured from the
  OF-RR cassettes, and a stand-in check that each new seed can pass.
- The list holds at least: a literal `headers` init, a const-bound init, a
  secret in a header, a credential in a header, a two-hole case filled one
  hole per turn with the current tool, and a hole in an annotated `const`. It
  corrects the two prompts that describe several holes.

### W2-P8b: Response init headers

One unit, because the runtime layer also refuses `headers`: no source reaches
the runtime copy until the checker admits it. First the implementer changes
the checker only and counts the failing tests of each `zig build` step. It
reports the count to the lead if the measured fallout does not fit the budget
(earlier ts-restriction units overran their budgets).

- The type checker admits a `headers` member in the init of `json`, `text`,
  `html`, and `rawJson` (Decision 18). Its type must resolve to a record of
  required `string` members. ZTS203 refuses an unresolved type, a `Dict`, an
  optional or non-string member, a name that is not an HTTP token, a reserved
  name, two names that differ only in case, and a literal value with CR, LF,
  or NUL.
- The helpers copy each own string member of `init.headers`. The copy refuses
  a reserved name and runs `validateHeaderPair`. A refusal is a runtime error,
  so the request answers 500. This closes P8 finding 4. Both the engine
  builtins and the runtime wrappers take this path.
- Flow `makeResponse` writes the deep flow of the whole `init.headers` value
  into the header cells, not one write per declared name, so a member hidden
  by width subtyping keeps its labels. `flow_analyzer_version` moves from 11
  to 12. ZTS401 and the two flow messages say "body or header". The owner
  regenerates the policy hash.
- The generated `.d.ts` `ResponseInit` gains `headers`.
- Docs: `docs/ts-restrictions.md` changes the Response init rows (owner
  approval through Decision 18). D-019 records the result. `docs/user-guide.md`
  and `docs/typescript.md` describe headers and state that the `zttp:http`
  `cors()` result cannot be passed, because its type is `object`.
  `docs/roadmap.md` and the changelog follow.
- Tests first: flip the pinned refusals (`pipeline_tests.zig`, the
  `flow_interp.zig` test that ignores init headers,
  `tests/corpus/check/bad/response_init_headers`, the parity golden, and the
  restriction probes). Add corpus cases: a secret in a header (ZTS400), a
  credential (ZTS401), a const-bound init, a helper-returned init, a
  width-widened record that hides a secret, a reserved name, and a bad name.
  Add a test that a `user_input` body with a header keeps `injection_safe`.
  Add a smoke-v1 step: `zttp serve` answers with a handler header, checked
  with `/usr/bin/curl -i`, and a `zttp test` fixture that asserts it.
- Mutants: `zig build test-analyzer-mutants` covers the header flow write.

### W2-P9a2: hole frames report the type of their position

- A hole in a return position reports the return type, as today. A hole that
  initializes an annotated `const` reports the annotation. Every other
  position reports `"unknown"`, as `contract_types.zig` promises. A further
  position is added only when a W2-P11a case needs it.
- Tests first: the three positions in `precompile_check_tests.zig`.

### W2-P11b: the corpus cases

- `record_corpus` gains the W2-P11a cases and the two prompt corrections. The
  count literals, the seeds, and the stand-in checks follow.

### W2-P11c: the re-record (owner)

- The owner runs the recorder, then the offline replay, then
  `zig build test-expert-app -Devidence-publish=true`, as
  `docs/internals/cassette-recording.md` describes. The lead updates the
  coverage identity and the measured floor, and the proof-ratchet skip rows
  that name a generation (the OF-RR lesson of `f950e9e2`).
- Gate: `bash scripts/verify.sh` on an empty cache, and the full
  `zig build test-analyzer-mutants`.

### W2-DOC: website and changelog (lead)

- `../ZTTP-WEBSITE` describes Response headers and the hole refusal in its
  "On main, not released" section. `deno task verify` passes. Commit locally.

## Decisions for the owner

- **Decision 18: the header shape.**
  - (a) A record of required `string` members, checked at check time, and the
    runtime copy and the flow write cover what width subtyping hides. One
    predicate defines the reserved names: `content-type`, `content-length`,
    `connection`, `transfer-encoding`, `keep-alive`, `upgrade`, `te`,
    `trailer`, and every name that starts with `proxy-`, `zttp-`, or
    `x-zttp-`. (Recommended: a name error shows at check time, and the
    runtime refuses what the check cannot see.)
  - (b) As (a), and also admit `Dict<string>`. Not recommended: a reserved or
    bad name then fails only at run time.
  - (c) As (a), but admit `content-type`. Not recommended: a `Response.json`
    with an HTML content type defeats the flow `injection_safe` defense.
- **Decision 19: holes.**
  - (a) The veto refuses a growth of the hole count of a file; `zttp build`,
    `deploy`, and `compile` refuse every hole; a hole frame reports a type only
    for a return or an annotated `const`. P9b (batch fills) and P9c
    (skeletons) wait until a recorded case shows a cost. (Recommended: it
    keeps the stepwise fill, a signed build cannot carry a 501 stub, and the
    frame reports no type that it cannot know.)
  - (b) As the 2026-11-29 plan: `prove` refuses every hole, and P9b and P9c are
    built now. Not recommended: it breaks the stepwise fill, and no
    measurement shows a need for P9b or P9c.
  - (c) As (a), and build P9b now.
- **Decision 20: order.**
  - (a) The green units first (SI-U6, W2-D3, W2-P8a, W2-P9a1, W2-P11a), then
    the red units, then the re-record. Decision 4 (move the evaluation
    harness) comes after the window. (Recommended: the replay stays red for
    the shortest time, and the move then works on settled files.)
  - (b) Decision 4 before W2-P8b, so that W2-P11b edits the files in their new
    place.
- **Decision 21: reach.**
  - (a) No reach report. P11 grows the corpus and keeps the flat list.
    (Recommended: a corpus of this size leaves most codes untripped, so the
    report would show little, and it would be a fourth measure.)
  - (b) `docs/evidence.json` groups the codes by catalog producer.
- **Decision 22: the proof cache and handler headers.**
  - (a) The cache does not store a response that carries a header other than
    the helper's own. (Recommended: it closes P8 finding 8 for headers with
    the smallest change.)
  - (b) Store it, and document that a handler must send `Vary` or
    `Cache-Control: private`. Not recommended: the safe result depends on the
    author.

## Out of scope

- `P10` waits for a recurring `model_retry` code (Decision 2 (a)).
- The probable cache defect for a body that echoes a request header. The lead
  reports the probe result in W2-P8a, and a fix goes to the owner as its own
  decision.
- Response headers in the contract, in `zttp gen-tests`, and in
  `path_analyzer_version`.
- Several `Set-Cookie` values in one response, and a typed result for the
  `zttp:http` `cors()` export.
- Retirement of the 8 numeric opcodes.

## Progress

| Unit | Result | Commit | Check |
|---|---|---|---|
| SI-U6 | `CheckContext.loadBounded` keeps the `stop_at_dir` bound; `edit_simulate.simulate` takes its schema, policy, and `requiredProperties` from it, so the hole fill, the repair-apply lane, `canonicalize.simulateRepairsFromSource`, and the agent protocol `simulate` request refuse a change that loses a required property; a load failure is now `PolicyContextFailed`; the `edit_simulate` tests were collected by no test root, and `test-zts-cli` now runs them (282 passed); two tests failed before the fix (filtered); the replay is unchanged (244 cases, 0 differences); 62 calls | `a05a396a` | `bash scripts/verify.sh` passed on an empty cache (implementer and lead) |
