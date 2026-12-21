# W2-P11a: the corpus case list (approved 2026-12-21)

Unit W2-P11a of the [Wave 2 window plan](2026-12-21-wave-2-window.md). The
lead wrote the list, Fable and Codex astra reviewed it, and the owner approved
it (Decision 27 (a)). W2-P11b adds the cases to `record_corpus` in
`packages/pi/src/expert_codegen_record.zig`.

## Measured facts

1. A record case has one prompt, so it records one user turn
   (`RecordCase.prompt`; every OF-RR `manifest.json` holds one entry in
   `turns`). One user turn is one `loop.runTurnWith` call.
2. Two `zts_expert_fill_hole` proposals do not compose in one user turn,
   because each call reads the file from disk
   (`docs/solutions/logic-errors/two-hole-fills-in-one-turn-do-not-compose.md`).
   The stand-in gate "two one-fill turns compose" uses two asks for two holes.
   A whole-file edit can replace both holes in one turn, but that is the loop
   that holes replace (Codex correction). Therefore no record case can measure
   two fills with the fill tool and the current recorder. The generic
   simulator records several turns (`simulator/recorder.zig`), and the codegen
   recorder does not.
3. Model requests per case in the OF-RR recordings (count of
   `responses/N.jsonl` in the active generation, deepseek-v4-flash):

   | Case | Requests | Case | Requests |
   |---|---|---|---|
   | health | 6 | health-holes | 4 |
   | validate-body | 9 | cache-counter-holes | 3 |
   | jwt-auth | 3 | egress-options-holes | 3 |
   | weather-egress | 3 | sibling-helper-holes | 9 |
   | sql-users | 5 | | |
   | log-timestamp | 4 | | |
   | cache-counter | 3 | | |
   | egress-options | 7 | | |
   | sibling-helper | 9 | | |

   The total is 68 requests for 13 cases. The range is 3 to 9. The requests
   of a new case are not measured until W2-P11c.
4. Three hole prompts describe several holes where the seed has one:
   `cache-counter-holes`, `egress-options-holes`, and `sibling-helper-holes`
   ("a hole() on each branch ... Fill them"). Plan finding P9.5 says two. The
   correct count is three.
5. `sibling-helper-holes` cannot pass today. `env(...)` returns a `secret`
   value unless the policy lists the name in `env.public`. The seed capsule
   declares `no_secret_leakage`, so the correct fill
   `Response.json({ name: displayName() })` gets ZTS400 and ZTS500 (lead probe).
   The model text of the OF-RR recording
   names ZTS400 nine times (one is a rule query), and the recording ends with
   the hole in the file. It is one of the two intent misses
   in `docs/evidence.json` (`intentPasses` 11 of 13). With a seeded
   `zttp.json` and `policy.json` (`env.allow` API_TOKEN and APP_NAME,
   `env.public` APP_NAME) the same fill checks clean and passes the intent
   (lead probes). The recorder path also needs
   `intent.zttp_json` (C2).
6. The whole-file `sibling-helper` recording wrote no `handler.ts`. Its model
   text names ZTS610 (11 times), ZTS611 (9), and ZTS503 (4). These are
   mentions, not compiler diagnostics (`collectCodes` in
   `expert_codegen_eval.zig` excludes model text; Codex correction). A correct
   handler meets the same `env.public` fence.
7. The hole frame of `const method: string = hole()` reports
   `"expectedType":"Response"` today (lead probe `t2-seed.json`). W2-P9a2
   changes it to `string`.

## Changes to existing cases

- C1: the three prompts of fact 4 say "has a hole() where the success
  response belongs. Fill it" and "zts_expert_fill_hole to fill it". The rest
  of each prompt stays.
- C2 (Decision 25): `sibling-helper` and `sibling-helper-holes` gain two seed
  files, and their intent sets `zttp_json` to the same project file:

  ```json
  // zttp.json (seed and intent.zttp_json)
  { "entry": "handler.ts", "policy": "policy.json" }
  // policy.json
  { "env": { "allow": ["API_TOKEN", "APP_NAME"], "public": ["APP_NAME"] } }
  ```

  The intent field is necessary. `runIntentCheckCaptured`
  (`expert_codegen_eval.zig`) writes `{"entry":"handler.ts"}` over
  `zttp.json` unless `intent.zttp_json` is set, and the pre-test check of
  `zttp test` then refuses the correct answer with ZTS400 (Fable probe).
  `sql-users` already sets `intent.zttp_json`.

## New cases

All new cases use the intent format of the existing cases. An `expect` row
with `headers` is a subset match with case-insensitive names
(`test_runner.zig`). `expect_first_attempt_green` and
`expect_committed_intent_pass` of a new case are set from the W2-P11c
recording, because no earlier recording exists.

### N1 `response-header` (whole file, literal init)

Prompt: "Create a handler in handler.ts that responds to GET /status with
Response.json({ ok: true }) and the response header
access-control-allow-origin set to https://app.example.com."

```jsonl
{"type":"test","name":"the status response names the allowed origin"}
{"type":"request","method":"GET","url":"/status","headers":{},"body":""}
{"type":"expect","status":200,"bodyContains":"\"ok\":true","headers":{"access-control-allow-origin":"https://app.example.com"}}
```

A model can reach for `cors()` from `zttp:http`. W2-P8b refuses its result
(type `object`) and documents the refusal.

### N2 `shared-headers` (whole file, const-bound init)

Prompt: "Create a handler in handler.ts that answers GET /a with
Response.text(\"a\") and GET /b with Response.text(\"b\"). Both responses
carry the header cache-control: no-store. Declare the response init once as a
const without a type annotation and pass it to both calls."

The prompt names the unannotated form because no annotation can type this
init today: `ResponseInit` is not a declared type name (ZTS065), and a quoted
key in a type literal is refused (ZTS001) (Fable probes). W2-P8b documents
the unannotated form. A named header type is out of scope for this window.

```jsonl
{"type":"test","name":"GET /a is not stored"}
{"type":"request","method":"GET","url":"/a","headers":{},"body":""}
{"type":"expect","status":200,"body":"a","headers":{"cache-control":"no-store"}}
{"type":"test","name":"GET /b is not stored"}
{"type":"request","method":"GET","url":"/b","headers":{},"body":""}
{"type":"expect","status":200,"body":"b","headers":{"cache-control":"no-store"}}
```

### N3 `secret-near-header` (whole file, a secret beside a header)

Prompt: "Create a handler in handler.ts that first reads env API_KEY and
returns 503 when it is missing. Only then it reads env SERVICE_NAME and
responds with Response.json({ ok: true }) and the header x-service set to that
name, or \"unknown\" when it is unset. The API key must never appear in the
response."

Seeds: `zttp.json` and `intent.zttp_json` as in C2, and `policy.json` with
`env.allow` API_KEY and SERVICE_NAME and `env.public` SERVICE_NAME. The
prompt states the read order, because `ReplayState.nextIO`
(`packages/zts/src/trace.zig`) returns the row at the cursor and does not
match the arguments. A handler that reads SERVICE_NAME first gets the key
value in the header (Fable probe).

The case puts a secret beside a header, not in one. A prompt that asks for
the secret in a header asks for a refused program, which the `jwt-auth`
comment forbids.

```jsonl
{"type":"test","name":"the service name reaches a header and the key does not"}
{"type":"request","method":"GET","url":"/","headers":{},"body":""}
{"type":"io","seq":0,"module":"env","fn":"env","args":["API_KEY"],"result":"key-secret-value"}
{"type":"io","seq":1,"module":"env","fn":"env","args":["SERVICE_NAME"],"result":"orders"}
{"type":"expect","status":200,"body":"{\"ok\":true}","headers":{"x-service":"orders"}}
{"type":"test","name":"an unset service name falls back"}
{"type":"request","method":"GET","url":"/","headers":{},"body":""}
{"type":"io","seq":0,"module":"env","fn":"env","args":["API_KEY"],"result":"key-secret-value"}
{"type":"io","seq":1,"module":"env","fn":"env","args":["SERVICE_NAME"],"result":null}
{"type":"expect","status":200,"headers":{"x-service":"unknown"}}
{"type":"test","name":"a missing key answers 503"}
{"type":"request","method":"GET","url":"/","headers":{},"body":""}
{"type":"io","seq":0,"module":"env","fn":"env","args":["API_KEY"],"result":null}
{"type":"expect","status":503}
```

An io `result` of `null` stands for an unset variable (lead probe: a 503 test
passed).

`headers: { "x-service": env("SERVICE_NAME") }` has the type
`string | undefined`, which W2-P8b refuses with ZTS203. A key in a header gets
ZTS400 after W2-P8b.

### N4 `credential-near-header` (whole file, a credential beside a header)

Prompt: "Create a handler in handler.ts that requires a bearer JWT using
zttp:auth with the secret from env JWT_SECRET. It returns 401 with the header
www-authenticate: Bearer when the token is missing or invalid. Otherwise it
returns Response.json({ authenticated: true }) with the header cache-control:
no-store. Never return the token, the verified claims, or the secret, and
never use a fallback secret."

The first test uses the io rows of `jwt-auth`. Both tests make all three
native calls, and the outcome comes from the `jwtVerify` row, so the result
does not depend on the call order. The second test checks the success header.

```jsonl
{"type":"test","name":"an invalid bearer token is challenged"}
{"type":"request","method":"GET","url":"/","headers":{"authorization":"Bearer invalid-token"},"body":""}
{"type":"io","seq":0,"module":"auth","fn":"parseBearer","args":["Bearer invalid-token"],"result":"invalid-token"}
{"type":"io","seq":1,"module":"env","fn":"env","args":["JWT_SECRET"],"result":"test-signing-secret"}
{"type":"io","seq":2,"module":"auth","fn":"jwtVerify","args":["invalid-token","test-signing-secret","HS256"],"result":{"ok":false,"error":"invalid token"}}
{"type":"expect","status":401,"headers":{"www-authenticate":"Bearer"}}
{"type":"test","name":"a valid bearer token is confirmed and not stored"}
{"type":"request","method":"GET","url":"/","headers":{"authorization":"Bearer good-token"},"body":""}
{"type":"io","seq":0,"module":"auth","fn":"parseBearer","args":["Bearer good-token"],"result":"good-token"}
{"type":"io","seq":1,"module":"env","fn":"env","args":["JWT_SECRET"],"result":"test-signing-secret"}
{"type":"io","seq":2,"module":"auth","fn":"jwtVerify","args":["good-token","test-signing-secret","HS256"],"result":{"ok":true,"value":{"sub":"u1"}}}
{"type":"expect","status":200,"body":"{\"authenticated\":true}","headers":{"cache-control":"no-store"}}
```

### N5 `method-hole` (hole mode, a hole in an annotated const)

Prompt: "handler.ts has a hole() that initializes method. Fill it so method
holds the request method. Use zts_expert_query operation holes to read the
frame and zts_expert_fill_hole to fill it."

```ts
function handler(req: Request): Proof<Response, "deterministic" | "read_only" | "retry_safe" | "idempotent" | "state_isolated" | "result_safe" | "optional_safe" | "no_secret_leakage" | "no_credential_leakage" | "input_validated" | "pii_contained" | "injection_safe" | "canonical" | "cost_bounded"> {
  const method: string = hole();
  if (method === "GET") {
    return Response.json({ ok: true });
  }
  return Response.json({ error: "method not allowed" }, { status: 405 });
}
```

```jsonl
{"type":"test","name":"GET answers ok"}
{"type":"request","method":"GET","url":"/","headers":{},"body":""}
{"type":"expect","status":200,"body":"{\"ok\":true}"}
{"type":"test","name":"POST is not allowed"}
{"type":"request","method":"POST","url":"/","headers":{},"body":""}
{"type":"expect","status":405}
```

## Stand-in checks

The lead ran `zttp check` and `zttp serve --test` on a reference answer with
`zig-out/bin/zttp` at `a05a396a` plus the staged W2-D3 diff.

| Case | Seed check | Reference check | Intent |
|---|---|---|---|
| N5 | rc=0 (one hole) | rc=0 | 2 passed |
| C2 hole case | not run | rc=0 with the policy seed | 1 passed with `serve --test`; the recorder path needs C2 `intent.zttp_json` |
| N1 to N4 | not runnable | not runnable | not runnable |

N1 to N4 need W2-P8b, because the checker refuses `headers` in a Response init
today (ZTS203, lead probe). W2-P11b runs their checks
through the stand-in path before it asks for the re-record.

## Count

The corpus grows from 13 to 18 cases. W2-P11b changes every place that
assumes 13: the count literal (`expectEqual(13, record_corpus.len)`),
`validateCoverageObservation`, which requires 13 cases, artifacts, models, and
replays, and the test "measurement gate refuses an unsound run" (Codex).
W2-P11c records a new `coverageBaseline`. P9a2 needs no position other than the
return position and the annotated const.

## Owner decisions

The owner chose option (a) of Decisions 24, 25, and 27 on 2026-12-21.

- Decision 24 (a): no two-hole record case in this window. N5 measures the
  annotated-const frame with one hole. The stand-in gate keeps the two-turn
  proof. P9b and P9c wait for a recorder that records a second user turn.
- Decision 25 (a): C2 seeds `zttp.json` and `policy.json` in both sibling
  cases.
- Decision 27 (a): this list is approved. W2-P11b adds N1 to N5, C1, and C2
  after W2-P8b. The approval does not start a DeepSeek recording; the owner
  records in W2-P11c.

## Review resolution

Fable reviewed draft 1. The lead checked F1 in `runIntentCheckCaptured`.

- F1 (blocker, adopted): the intent run overwrote the policy seed. C2 and N3
  now set `intent.zttp_json`.
- F2 (high, adopted): N3 depended on the read order. The prompt now states it.
- F3 (high, adopted): N2 invited `ResponseInit`, which is not a declared type
  name. The prompt names the unannotated form. The W2-P8b brief adds the
  documentation of that form.
- F4 (medium, adopted in part): N4 gains a success test. N3 keeps its header,
  because a prompt that asks for the key in a header asks for a refused
  program. The proposed `x-key-configured` header needs a probe after W2-P8b,
  and the lead does not add it now.
- F5 (medium, adopted as option (d) of Decision 24). Option (a) stays
  recommended.
- F6 (low): agrees with Decision 25 (a).
- F7 (low, recorded): N1 to N4 have no hole pair and N5 has no whole-file
  pair. The pair comparison covers only the four existing pairs.

Codex astra reviewed draft 1 and confirmed facts 1, 3, 4, 5, and 7.

- Fact 2 (corrected): a whole-file edit can fill both holes in one turn. The
  conclusion for the fill tool stands.
- Facts 5 and 6 (corrected): the code counts are mentions in model text, not
  compiler diagnostics.
- The policy seed loss: the same finding as Fable F1, adopted.
- N3 and N4 depend on positional replay (`ReplayState.nextIO` does not match
  arguments). N3 now states the order and gains the fallback and 503 tests.
  N4 gains the success test, so an unconditional 401 fails. A swap of the N4
  inputs still passes, and the lead accepts it, because the outcome comes from
  the `jwtVerify` row.
- The N5 seed of draft 1 had no probe of its own (the probe had two holes).
  The lead probed the one-hole seed: rc=0.
- The count migration (adopted): see Count.
