# One owner per analyzer fact, step 3, 2026-12-20

Status: revision 2, after a Fable review and a Codex astra review. The owner
approved Decisions 8 and 9 (option (a)) on 2026-12-20, and Decisions 10 and 11
(option (a)), which came from the reviews, on the same day. This is next-steps Step 3,
which the owner scheduled on 2026-12-18 (Decision 1 (a)). Step 2 (ring `RT`)
used the same pattern: one shared file owns a rule, and each pass keeps its
own walk. The plan DAG ring will be `OF`.

## Findings

A research agent read the source and ran CLI probes on a private build of
`655ea0ab` (`ca699216` differs only in docs). Probes:
`~/.handoffs/ZTTP/step3-probes/`, `~/.handoffs/ZTTP/step3-fable/`. Report:
`~/.handoffs/ZTTP/step3-findings.md`. "Lead" marks a probe that the lead ran
again.

1. Route table (family 5). The router (`router.zig` `matchRoute`) runs the
   first key that matches, compares the method ignoring case, and lets `:x`
   and `*` match a literal segment. `contract_builder` records the facts of
   each key's own handler and keeps the first of two equal keys
   (`hasApiRoute`). Lead: each table below passes `zttp check` (exit 0), the
   contract says `POST /a` has `requiresBearer: true` (from `postA`), and
   `POST /a` with no credentials returns 200 with body `b`:
   - `{ "POST /a": postA, "POST /a": postB }` (the runtime keeps the last
     value of a duplicate key);
   - `{ "POST /:x": postB, "POST /a": postA }`;
   - `{ "post /a": postB, "POST /a": postA }`.
   `contract_diff` reads `requiresBearer` to report a lost 401, so a false
   value also hides a security change.
2. The profile accepts a duplicate key in an object literal. A quoted name
   key, a numeric key, and a computed key are refused (ZTS001), so the
   duplicate needs two equal string keys, also with different escapes:
   `{ "a b": 1, "a\u0020b": 2 }` passes. One tracked file has a duplicate:
   `tests/corpus/check/bad/match_duplicate_field_in_pattern.ts` (expects
   ZTS603 today).
3. Literal argument (family 7). `strict_checker.isStaticComputedKey` accepts
   a string or integer literal, or a `const` bound to one, through chains,
   matched by binding identity (`scope_id`, `slot`). `extractLiteralArgAt`
   and `flow_interp.declaredLabels` accept only a string literal. Probes:
   `const KEY = "PUBLIC_NAME"; env(KEY)` gets a false ZTS400 under
   `env.public`. `const URL = "https://..."; fetch(URL)` passes, and the
   contract lists no endpoint. A `const` read inside an arrow callback is an
   upvalue, and strict refuses it (ZTS602).
4. Response status (family 8). `path_generator.statusFromOptions`: last
   wins, an integer outside 100 to 599 gives 500, a non-literal is unknown.
   `contract_builder.extractStatusFromOptionsNode`: first wins, range 0 to
   65535. `handler_analyzer.extractStatusFromOptions`: first in-range value,
   else 200. Probes: `{ status: 201, status: 202 }` runs as 202 (contract
   201); `99`, `0`, `700`, `70000`, `-1` run as 500 (contract 99, 0, null,
   null, null); `200.5` runs as 200; `const CREATED = 201` runs as 201
   (contract null). The CLI does not reach `handler_analyzer`: its callers
   are `precompile.zig` and `precompile_contract.analyzeRoutes`.
5. Binding to a function body (family 4). `route_resolution`,
   `contract_builder`, and `effect_inference` each have `resolveFunctionNode`;
   only the first checks mutation. `flow_interp.buildModuleNames` refuses an
   assigned global and resolves only a `const` arrow. The profile refuses
   each probed shape that separates them (ZTS001, ZTS072, ZTS074, ZTS310,
   ZTS217, ZTS071). That no admitted program separates them is an inference.

## Target

- The profile refuses a duplicate key in an object literal, and a route key
  that an earlier key of the same table always matches first.
- One function returns the literal node behind an argument. The strict
  check, the contract, the flow pass, and the status rule read it.
- One Response status rule: an in-range integer literal, or unknown. An
  out-of-range or float literal status is refused.
- `route_resolution` owns the route-table entries and the binding-to-body
  resolution.

## Units

The units run one at a time on local `main`. Each unit first adds a test
that reproduces its defect and records that the test failed before the fix.
Each commit follows a passing `bash scripts/verify.sh`. A unit that adds
mutant rows also passes `zig build test-analyzer-mutants`. If the
`test-expert-app` replay changes, the unit waits for the `D-W2` window
(D-012). Each new code needs a parser or checker error kind, a
`diagnostic_catalog.zig` mapping, a `restriction_registry.zig` entry, a row
in `docs/ts-restrictions.md`, refusal and clean probes for
`test-ts-restrictions`, a regenerated `docs/restrictions-to-proofs.md`, and a
bad corpus case.

| Unit | Owner | Budget | Needs | Work |
|---|---|---|---|---|
| U1 | Sonnet | 120 calls | none | Refuse a duplicate object-literal key |
| U2 | Sonnet | 120 calls | none | Refuse a covered route key |
| U3 | Sonnet | 120 calls | none | One literal-node rule |
| U4 | Sonnet | 160 calls | U1, U3 | One Response status rule |
| U5 | Sonnet | 120 calls | U2 | `route_resolution` owns tables and bindings |

### U1: refuse a duplicate object-literal key

- In `Parser.parseObjectLiteral` (`parser/parse.zig`), a new parser code
  (ZTS033, the first free one) refuses a key whose decoded value equals an
  earlier key of the same literal. Nested literals are separate. Keys after a
  leading spread compare only with each other.
- Bad corpus cases: the finding-1 duplicate table and the escape pair of
  finding 2. The golden of `match_duplicate_field_in_pattern` moves to
  ZTS033.
- Out of scope: a duplicate member in a type literal.

### U2: refuse a covered route key

- `route_resolution` refuses a key of a stable route table when an earlier
  key of the same table matches every request that it matches: the same
  method ignoring case, and each segment equal, or the earlier segment is
  `:name`, or the earlier segment is `*`. The rule must use the segment
  split of `router.zig` `matchRoute`.
- An earlier key that is more specific (`"GET /users/me"` before
  `"GET /users/:id"`) stays admitted.
- Acceptance: the second and third tables of finding 1 are refused with the
  new code; `zttp serve` is not needed after the refusal.

### U3: one literal-node rule

- A new shared function returns the literal node (`lit_string` or `lit_int`)
  of a literal, or of an identifier that names a `const` with a literal
  initializer, through chains up to `max_resolution_depth`. It matches the
  binding identity (`scope_id`, `slot`, local or global, `const`), never the
  name. An upvalue answers "not static". Thin readers return the string or
  the integer.
- `strict_checker` deletes `static_literal_bindings` and calls it.
  `contract_builder.extractLiteralArgAt` and `flow_interp.declaredLabels`
  call it. `flow_interp.declassifies` keeps its integer-literal bound
  (D-015) and does not call it.
- Acceptance: the `const KEY` probe passes, and the contract lists
  `PUBLIC_NAME`; the `const URL` probe lists the endpoint with
  `dynamic: false`; a three-link chain gives one answer in all three passes;
  these keep their verdict: a `const` bound to a secret env name (ZTS400), a
  parameter of a sibling function with the same name, a `let`, a `const`
  bound to a non-literal, and an upvalue read (ZTS602). Mutant rows on the
  shared function.

### U4: one Response status rule

- One shared function answers an integer literal in 100 to 599, read
  through the U3 function, or unknown. ZTS203 also refuses an integer
  literal outside 100 to 599 and a float literal (Decision 11).
  `path_generator` and `contract_builder` (unknown gives `null`) call it.
- Before dispatch, the lead finds a test path through
  `precompile_contract.analyzeRoutes`. If one exists, `handler_analyzer`
  calls the rule and maps unknown to "no static pattern", not 200. If none
  exists, U4 leaves `handler_analyzer` and the plan records it.
- Pre-check result (lead, 2026-12-20): the `HandlerAnalyzer` tests in
  `pipeline_tests.zig` run the same two calls as `analyzeRoutes`, so
  `handler_analyzer` stays in U4. Its routes reach the contract `routes`
  list. `handler_analyzer` is in the engine tier and `literal_node.zig` is
  in the compiler tier, so U4 first moves `literal_node.zig` to the engine
  tier, and the status rule lives there. Budget 160 calls (U3 used 158).
- Acceptance: `status: 700`, `99`, `-1`, `70000`, and `200.5` are refused;
  `const CREATED = 201` gives 201 in the contract; `{ ...BASE, status: 201 }`
  gives 201. Tests have no duplicate keys. A "first wins" mutant is
  equivalent after U1; record it so.

### U5: route_resolution owns tables and bindings

- `route_resolution` gets one public reader for the entries of a stable
  route table, and `resolveFunctionNode` becomes public. `ContractBuilder`
  gets the module facts that `Resolver.init` needs. `contract_builder`
  reads its routes from the reader and deletes `resolveObjectLiteralNode`,
  its `resolveFunctionNode` copy, and the `hasApiRoute` skip.
  `effect_inference` calls `resolveFunctionNode`, also in
  `includeReachableCallEffects`, and deletes its copy.
- Acceptance: no verdict, contract golden, or census changes on admitted
  code. For a refused table, the contract that `zttp check --contract`
  still writes loses its routes and sets `routes_dynamic: true`; fixtures
  that pin such a contract move.

## Progress

The expert replay (`test-expert-app`) is red by plan from U1 until the owner
re-records after U4 (Decision 12 (a)), because the restriction matrix hash and
the policy hash are model-visible in `meta`. Each unit is accepted when
`zig build test` fails only on that replay test and every later route of
`tooling/verification_routes.zig` exits 0.

| Unit | Result | Commit | Check |
|---|---|---|---|
| U1 | ZTS033 refuses a duplicate object-literal key in `parseObjectLiteral`; the duplicate route table and the escape pair failed before the fix | `4b3477a4` | `zig build test` red only on the replay; nine later routes passed (lead run) |
| U2 | ZTS311 refuses a route key that an earlier key covers (`route_resolution.keyCovers`); the three covered tables failed before the fix; the policy hash moved to `3174dcd8...` (owner ran the regeneration) | `47577983` | `zig build test` red only on the replay; ten later routes passed |
| U3 | `literal_node.Index` gives strict, the contract, and flow one literal rule; five const-chain tests failed before the fix; strict refuses a chain of more than 8 links; no pins moved; 158 calls | `ea2734e6` | `zig build test` red only on the replay (lead, empty cache); nine later routes passed; analyzer mutants 70 of 70 and precompile 3 of 3 killed; the runtime table waits for the re-record |
| U4 | `literal_node` moves to the engine tier and owns the status rule for the contract, `handler_analyzer`, `path_generator`, and the type checker; ZTS203 refuses a literal status outside 100 to 599, a negated integer, or a float (Decision 11 (a)); the const-status, `{}`, spread, and range tests failed before the fix; the restriction hash moved to `611c3d46...`, the policy hash did not move; 151 calls | `93cd6ec1` | `zig build test` red only on the replay (lead, empty cache); nine later routes passed (implementer run); analyzer mutants 80 killed and 1 equivalent of 81, precompile 3 of 3; the lead corrected two mutant rows; the runtime table waits for the re-record |
| OF-RR | The owner re-recorded the 13-case DeepSeek corpus (Decision 13 (a)); first-attempt green 7 of 13, reached green 11, intent 11; pins `health` true to false (ZTS056 first draft), `jwt-auth` and `cache-counter` false to true; coverage floor ZTS400, ZTS502, ZTS610, ZTS611 (ZTS500 left); `docs/evidence.json` republished | `4c4d4f80`, `864dbb74`, `f950e9e2` | offline `test-expert-app` passed; full `test-analyzer-mutants`: analyzer 80 killed and 1 equivalent, precompile 3 of 3, runtime 4 of 4; the first lead `verify.sh` ran on the warm shared cache and gave a stale pass, while `test-proof-ratchet` failed on 5 skip rows that named deleted generations; `f950e9e2` points them at the new generations, and `verify.sh` then passed on an empty cache |
| U5 | `route_resolution` owns route tables and bindings: `routeEntries` is the one route-table reader, and the contract and effect inference share `resolveFunctionNode`; six contract helpers and two effect-inference copies are deleted; a table with a covered key now gives no routes and `routes_dynamic`, a call to a function name that an assignment replaces marks the effect summary unknown, and an upvalue or argument no longer resolves to a declaration with the same scope and slot (refused programs only); `compiler_root` now imports `route_resolution`, whose tests never ran before; three parity rows moved; 133 calls | `538b4250` | `bash scripts/verify.sh` passed on an empty cache; analyzer mutants 84 killed and 1 equivalent of 85, precompile 3 of 3, runtime 4 of 4; the first gate run found two defective new rows, which the implementer fixed |

From OF-RR on, the replay is green, and each unit is accepted when
`bash scripts/verify.sh` passes.

## Open items outside this step

- `zttp check --contract` writes `contract.json` when the check fails.
- The run-time egress of a `fetch` whose contract says `dynamic: true` was
  not probed.
- A type literal admits a duplicate member.
- `keyCovers` lets a key with more than 8 parameters cover later keys, but
  `matchRoute` never matches such a key. Only an unrealistic key reaches it.
- ZTS203 does not refuse an out-of-range status inside a `const` init record,
  such as `const INIT = { status: 700 }`. Every status consumer reads that
  status as unknown, so no consumer records a wrong status.
- `contract_builder.extractApiRoutesFromCall` keeps a discarded
  `self.ir_view.getTag(arg_idx) orelse return;` that U5 made redundant.

## Review record

- Codex astra: `contract_builder` checks the range 0 to 65535, not none;
  U3 could not serve a numeric status (now a literal node); U5 must also
  replace the lookup in `includeReachableCallEffects`; `flow_interp` also
  refuses an assigned global. Fixed in findings 3 to 5 and the units.
- Fable F1 (blocking): a covered route key gives the same false contract
  without a duplicate. Lead reproduced it. New unit U2 and Decision 10.
- Fable F2 (blocking): the shared function returns the literal node. U3.
- Fable F3, F4: binding identity, chains, and upvalues. U3.
- Fable F5: refuse an out-of-range status. Decision 11.
- Fable F6: edge U1 to U4, the spread test, and the equivalent mutant. U4.
- Fable F7: the CLI does not reach `handler_analyzer`. U4 pre-check.
- Fable F8: the contract of a refused table changes. U5.
- Fable F9: same name means equal decoded value; the escape case. U1.
- Fable F10: type-literal duplicates stay out of scope; U5 runs after U2.

## Owner decisions

- Decision 8 (a), chosen 2026-12-20: refuse a duplicate object-literal key
  with a new code. Rejected: keep the form and read the last key (b).
- Decision 9 (a), chosen 2026-12-20: one shared rule for a literal
  argument, including a `const` bound to a literal. Rejected: string
  literals only (b).
- Decision 10 (a), chosen 2026-12-20: refuse a route key that an earlier key
  of the same table always matches first, with a new code (U2). The route can
  never run, like a duplicate `.with(...)` arm (ZTS216). Rejected: keep it and
  make the contract describe the handler that the router runs (b).
- Decision 11 (a), chosen 2026-12-20: refuse a literal `status` outside 100
  to 599, or a float literal, under ZTS203 (U4). Rejected: keep it and make
  the contract record what the runtime sends (b).
- Decision 12 (a), chosen 2026-12-20: U1, U2, and U4 move model-visible text,
  so one early re-record window follows U4. The `D-W2` window (P8, P9, P11)
  keeps its own recording. Rejected: wait for `D-W2` (b).