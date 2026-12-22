# Recording the codegen cassettes

The published convergence number is a measurement of a live model. It comes
from a corpus of recorded model turns, one cassette per case, replayed offline
by `zig build test-expert-app`. Replay is deterministic, needs no network and
no key, and is what `scripts/verify.sh` runs. Recording is the opposite: it spends real model
time, and for a hosted provider it sends handler source off the machine.

This page states how to record the eighteen current DeepSeek cases. The corpus
lives in `packages/pi/src/eval/expert_codegen_record.zig`.

## When a re-record is owed

A cassette pins the exact request that produced it, under three digests.
`request_context_sha256` covers the provider, the model id, the output and
reserve token budgets, the streaming mode, the request purpose, the cache
policy, the system prompt digest, and the tool schema digest.
`transcript_sha256` covers the conversation the turn had reached, tool results
included. `wire_request_sha256` covers the serialized request body itself.
Replay recomputes all three from the live build and refuses a cassette whose
digests no longer match, reporting `model_context_mismatch` or
`transcript_or_transient_prompt_mismatch` and failing with
`error.StaleCodegenCassette`.

An edit to the expert persona, to any skill or prompt template it embeds from
`packages/pi/src/skills/` and `packages/pi/src/prompts/`, or to any registered
tool's name, description, or input schema makes every cassette stale at once
through the first digest.

The other two are the ones a compiler change reaches, because anything the
compiler publishes into a tool result is part of the transcript: the module
registry payload, the inline handlers in
`packages/tools/src/example_registry.zig` behind `meta.payload.examples`, and
the compiler version string. The compiler version reaches the transcript
through the `zts_expert_query` metadata result. Every version bump therefore
owes a full recording. Bump the version last, and treat the bump and recording
as one change.

Handler files under `examples/` are not embedded and do not stale the corpus.
`example_registry.zig` carries its own inline handlers.

None of this is a defect in the pins. The recorded turn is what one model did
against one prompt, and re-pinning it against a different prompt would publish
a number no run produced.

A cassette can also run out of steps. If a compiler change makes the veto
reject a draft that used to pass, the turn retries and asks for one more model
call than the recording holds. The replay reports `ReplayMismatch` and names
the case.

## Before recording

Finish compiler, persona, protocol, and tool-catalog changes before recording.
Those inputs are part of the request identity, so recording first only creates
artifacts that the completed implementation must reject. A stale replay is the
expected state during a direct cutover.

Replay first. A failing replay tells you which cases are stale and confirms the
harness is sound offline:

```bash
zig build test-expert-app
```

Recording is gated on `ZTTP_CODEGEN_RECORD=1`. A hosted provider additionally
needs its API key **in the environment**: the recorder reads the key with
`getenv`, so a credential stored by `zttp auth` does not satisfy it. Without the
flag, or without the key, the recording test skips silently and the replay test
runs instead.

The recorder can run from an uncommitted source tree. Publication requires the
resulting source and recordings in a clean commit with accepted provenance.

## The command

```bash
ZTTP_CODEGEN_RECORD=1 ZTTP_CODEGEN_PROVIDER=deepseek \
  ZTTP_CODEGEN_TURN_TIMEOUT_MS=600000 \
  zig build test-expert-app -Dtest-filter="record codegen baseline corpus"
```

The recording run must select all eighteen cases. `ZTTP_CODEGEN_ONLY` and
`ZTTP_CODEGEN_LIMIT` cannot activate the current corpus.

### Environment

| Variable | Effect |
|---|---|
| `ZTTP_CODEGEN_RECORD=1` | Required. Without it the recording test skips. |
| `ZTTP_CODEGEN_PROVIDER` | Use `deepseek` for the current corpus. |
| `ZTTP_CODEGEN_MODEL` | Records against a model other than the provider default. |
| `ZTTP_CODEGEN_ONLY` | Records one case by name and leaves every other cassette untouched. |
| `ZTTP_CODEGEN_LIMIT` | Caps the case count, for a cheap small-scale validation before a full run. |
| `ZTTP_CODEGEN_TURN_TIMEOUT_MS` | Per-turn ceiling. Use `600000` for the current DeepSeek recording. |
| `ZTTP_CODEGEN_TOOLS` | Comma-separated allowlist that shrinks the model-facing tool catalog, for non-publishable experiments. It never drops `propose_change_set`, and it fails on a name matching no model-visible tool. |
| `ZTTP_CODEGEN_REPLAY_PROVIDER` | Replays a non-headline corpus. Recording ignores it. |

### The per-turn ceiling

`ZTTP_CODEGEN_TURN_TIMEOUT_MS` exists because a stalled generation is silence
rather than an error, and one stalled case would otherwise take the whole run
with it. The default of 180000 can truncate heavier hosted cases. The current
recording contract requires a 600000-millisecond ceiling.

A turn cut off by the ceiling can never replay. The replay finishes in
milliseconds and asks for one more model call than the recording holds, so the
recorder refuses to promote such a turn rather than emitting an artifact that
fails later as a false divergence. Raise the ceiling for the provider you are
recording against; do not lower it to make a run finish.

## Per provider

### DeepSeek (the default and the headline)

DeepSeek is `models.default_provider`, so a bare `zttp expert` uses
`deepseek-v4-flash` and the published convergence row describes the model a
user actually gets. Re-recording this corpus moves the headline number.

Handler source leaves the machine on a DeepSeek turn.

```bash
export DEEPSEEK_API_KEY=...          # must be in the environment, not just stored
ZTTP_CODEGEN_RECORD=1 ZTTP_CODEGEN_PROVIDER=deepseek \
  ZTTP_CODEGEN_TURN_TIMEOUT_MS=600000 \
  zig build test-expert-app -Dtest-filter="record codegen baseline corpus"
```

Registered models: `deepseek-v4-flash` (default) and `deepseek-v4-pro`.
`DEEPSEEK_BASE_URL` selects a different HTTPS root for a gateway; it must carry
no credential.

Artifacts: `packages/pi/src/eval/simulator/testdata/empirical/deepseek/codegen/`.

### Local artifacts

The sixteen local recordings remain parked historical artifacts. They do not
establish current replay compatibility or current model quality. The fifteen
saved sessions also remain historical and must refuse stale protocol identities.

## Which corpus this repository records

The recording target is one eighteen-case DeepSeek headline corpus. The local
provider remains available for interactive use. This release does not record
a separate local corpus.

## One case, or the whole corpus

Use `ZTTP_CODEGEN_LIMIT=1` only for a small pipeline validation. Discard those
artifacts. Then run the complete corpus with only the limit changed.

`ZTTP_CODEGEN_ONLY=<name>` is also diagnostic only. It cannot replace the
complete eighteen-case recording required after a protocol or language change.

A corpus must not be half re-recorded against two models: the replay asserts
that every cassette names the same model, because two would publish one row
averaging both.

## After recording

Replay offline to confirm that the new cassettes are sound. Then write the
record:

```bash
zig build test-expert-app                          # must pass with no stale case
zig build test-expert-app -Devidence-publish=true  # rewrites docs/evidence.json
```

The `test-expert-app` step installs `zttp` first, because the intent checks
drive the built binary rather than the engine directly. When the recording moves
a number, the first command fails with `EvidenceRecordStale`. The second command
replays again and writes the record.

Never edit `docs/evidence.json` by hand. The replay writes it.

A recording that moves a case's runtime intent outcome also moves its
`expect_committed_intent_pass` pin, and the gate that checks it requires the pin
to move in the same commit as the cassettes.

The pages `docs/convergence.md` and `docs/coverage.md`, their JSON files, and
their publish scripts no longer exist. The tag `v0.27.2` and the earlier tags
keep them readable.

## The evidence record

`docs/evidence.json` holds the result of the last headline replay. It has the
corpus version, the provider, the model, the case count, the pass counts, the
median round-trips, the intent counts, and the rule sets that the corpus trips,
does not trip, and reaches outside the registry.

The `test-expert-app` replay renders the record again on every headline run and
compares it with the committed file. When the bytes differ, the replay fails with
`EvidenceRecordStale`. It prints the first differing line and the write command.
An off-headline replay does not compare and does not write.

```bash
zig build test-expert-app -Devidence-publish=true
```

This command writes the file. Only the lead runs write mode. The lead lists each
diff of the file in the unit record (D-012).

The record at a commit is the replay of that commit. A release tag is the
published claim.

## See also

- [Convergence at v0.27.2](https://github.com/srdjan/zttp/blob/v0.27.2/docs/convergence.md) - the earlier
  published table and what a row means.
- [Coverage at v0.27.2](https://github.com/srdjan/zttp/blob/v0.27.2/docs/coverage.md) - the earlier
  page of the advertised rules that the corpus trips.
- [Test Steps](testing.md) - what each `zig build test*` step runs.
