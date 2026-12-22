# pi

The coding agent behind the `zttp expert` and `zttp ledger` CLI commands.
Linked only into the developer `zttp` binary, never into the pi-free `zts`
analyzer binary or the deployed `zttp-runtime`. Built in Zig against DeepSeek
and local MLX Chat Completions APIs,
driven by a pure turn state machine with a compiler-aware tool registry and a
mandatory compile-check veto on every edit.

Companion to Mario Zechner's TypeScript [pi-mono](https://github.com/badlogic/pi-mono).
Ported to Zig, scoped to this repo's lockdown policy: everything the
agent knows or does is baked into the binary at build time.

## Why

The agent's job is narrow:

1. Read a workspace.
2. Propose an edit in response to user intent.
3. Prove the edit passes every compiler rule before it lands.

Step three uses `aggregate_proof` over captured source baselines and candidates.
The caller applies its approval policy before `change_transaction` commits the
proved change set. Model tool calls cannot bypass that write path.

## Where it lives

```
packages/pi/
  src/
    app.zig               # entrypoint; parses ExpertFlags, dispatches to REPL / print
    agent.zig             # AgentSession: transcript, backend union, resolved provider identity, persistence
    agent_bootstrap.zig   # session startup: crash recovery, receipts, launch identity, resume
    agent_compaction.zig  # manual and automatic transcript compaction
    agent_admission.zig   # request controller, token budgets, overflow recovery
    agent_fork.zig        # fork and in-place rebuild of a session
    loop.zig              # runTurnWith: drives turn.zig state machine, owns I/O + retries
    turn.zig              # pure state machine (idle → awaiting_model → verifying_edit → ...)
    expert_workflow.zig   # deterministic task routing hints before first model round-trip
    change_set.zig        # canonical targets, normalized candidates, exact baselines
    workspace_snapshot.zig # captures and rechecks the complete proof read set
    aggregate_proof.zig   # proves the candidate change set against its baseline
    change_transaction.zig # recovered workspace owner, source commit, durable receipts
    transcript.zig        # OwnedEntry union + renderers
    expert_persona.zig    # buildSystemPromptWithContext: prologue + skill + live rule / feature / module snapshots + optional AGENTS.md
    repl.zig              # line-buffered REPL + slash command router
    print_mode.zig        # --print / --mode json
    commands.zig          # slash command table
    frontmatter.zig       # tiny YAML parser for skill / prompt .md files
    context/
      project_context.zig # AGENTS.md / CLAUDE.md walk from cwd → project root
    providers/
      models.zig          # compile-time model registry
      selection.zig       # pure launch, persisted identity, and default resolver
      tool_catalog.zig    # provider-neutral ordered model-tool catalog
      chat_completions.zig # Chat Completions body writer shared by local and deepseek
      response_sanitize.zig # response parse, inspection, and reasoning removal shared by local and deepseek
      local/              # MLX-LM Chat Completions decoder, readiness
      deepseek/           # DeepSeek Chat Completions client, decoder, endpoint policy
    registry/
      tool.zig            # ToolDef + JSON decoders
      registry.zig        # invoke / invokeJson / findByName
    tools/                # compiler and Pi primitives exposed to the model
    session/
      session_id.zig      # 26-char ULID
      paths.zig           # $HOME/.zttp/sessions/<cwd_hash>/<sid>
      events.zig          # Meta + NDJSON event append
      persister.zig       # OwnedEntry → events.jsonl
      reconstructor.zig   # events.jsonl → Transcript
    skills/
      catalog.zig         # @embedFile + comptime parse
      *.md                # six baked-in skills
    prompts/
      catalog.zig         # same shape, seven templates
      *.md
    eval/                 # evaluation and recording harness; no shipped code imports it, except a test edge in repl.zig
      simulator/          # cassette recorder, replay runner, promotion, corpus testdata
      standin/            # defect and hole seeds that the stand-in tests drive through the real loop with a scripted model client
      cassette_client.zig # cassette replay client
      cassette_record.zig # cassette writer and local capture server
      expert_codegen_record.zig # corpus recorder and replay
      expert_codegen_eval.zig   # code-generation quality measures
      expert_eval.zig     # routing-surface measures
      expert_evidence_identity.zig # corpus identity hash
      expert_security_probes.zig   # deterministic security probe cohort
      standin_range_tests.zig # data gates for the stand-in range
      standin_tests.zig, recorder_smoke_tests.zig, mlx_e2e_test.zig # test bodies; thin roots of the same names stay in src/
    test_support/
      tmp.zig             # shared IsolatedTmp for filesystem tests
      env.zig             # EnvOverride for setenv/unsetenv
      cwd.zig             # cwdPathAlloc helper
      lockdown.zig        # seal test: fails CI on forbidden runtime-extension substrings
```

## Lockdown policy

Nothing loaded at runtime that was not in the source tree at build
time. Each surface has exactly one source:

| Surface            | Single source                                       |
|--------------------|-----------------------------------------------------|
| Tools              | `app.zig:buildRegistry()`                           |
| Slash commands     | `const` table in `commands.zig`                     |
| Skills             | `@embedFile` + comptime parse of `skills/*.md`      |
| Prompt templates   | `@embedFile` + comptime parse of `prompts/*.md`     |
| Models             | `providers/models.zig`                              |
| System prompt      | `expert_persona.buildSystemPromptWithContext`       |

Adding to any of these requires a rebuild. No `~/.zttp/models.json`
loader, no `SYSTEM.md` or `APPEND_SYSTEM.md` override, no dynamic
library loading.

The one external input that reaches the system prompt is
`AGENTS.md` / `CLAUDE.md`, walked up from cwd to `.git/`. The loader
appends it as a labelled read-only project-context section; persona
text stays intact above. A hard cap refuses launch if the protected prompt and
complete applicable project instructions cannot fit; it never truncates the
instruction tail.

`test_support/lockdown.zig` enforces the policy mechanically: a
build-time seal test walks the source tree and fails if any `.zig`
file contains `~/.zttp/{skills,prompts,extensions,models.json}`,
`SYSTEM.md`, `APPEND_SYSTEM.md`, `dlopen`, `dlsym`, or `LoadLibrary`.

## Key features

### Proof and workspace commits

`propose_change_set` supplies candidates to the expert loop. The loop captures
authoritative baselines and the proof read set, obtains aggregate proof, and
applies the caller's approval policy. Rejections feed back as a `retry_draft`
turn event. Tools such as `pi_goal_candidate` may also run `edit_simulate` while
building a proposal; that result does not authorize a source write.

`change_transaction.RecoveredWorkspace` is the production source-write owner.
Acquisition holds the canonical workspace lock and completes recovery before
commit or receipt methods become available. Commit rejects another workspace's
prepared change set and rechecks the proof read set before source renames. A
failed commit requires closing and reacquiring the owner. Recovery may retain
durable progress before returning an error; it does not promise rollback.

The loop and ledger replay use this owner for commits. Agent startup
recovers before provider initialization, then separately acquires an owner to
reconcile pending receipts. For persisted sessions, session receipt storage
must succeed before workspace acknowledgement. A failed append leaves the
receipt pending for retry.

### Expert workflow hints (`expert_workflow.zig`)

Before the first model call for a turn, the host classifies common asks
such as route additions, proof goals, SQL work, JWT auth, and violation
repair. High-confidence matches append an `[expert workflow]` system note
to the transcript with the compiler-native tool route to try first. This
costs no model round-trip and does not authorize edits; every candidate
still goes through the compiler veto.

### Goal candidates (`tools/pi_goal_candidate.zig`)

`pi_goal_candidate` is a non-writing wrapper for supported deterministic
repairs. It calls `pi_repair_plan`, dry-runs repair intents through
`pi_apply_repair_plan`, and returns `proposed_content` only after
`edit_simulate` reports zero new violations. The model must still propose
those bytes through `propose_change_set`, which owns the vetoed write path.

### Project context (`context/project_context.zig`)

Walks cwd upward to `.git/` (inclusive). At each level reads `AGENTS.md`
then `CLAUDE.md` if present. Concatenates outer-first with path
headings. Caps: 64 KiB per file, 512 KiB total, 128 KiB final prompt.
Suppress with `--no-context-files`.

### Session protocol identity (`agent_bootstrap.zig`)

`meta.json` stamps a `protocol_hash` and the `policy_hash` from `zts.policyHash()`
at session create. `protocol_hash` comes from `current` in
`session/protocol_identity.zig`. It covers the persona, compiler version, agent
schema, policy, grammar, semantics, diagnostics, idiom table, restriction
matrix, builtin registry, example registry, and tool catalog.

On `--resume` or `--fork`, the bootstrap compares the stored hashes with the
current binary. If either hash differs, the bootstrap returns
`SessionProtocolMismatch` and the session does not start. The CLI tells the
user to start a new session with `zttp expert`. The bootstrap does not add a
note to the transcript and does not replay stale rule citations.

### Session persistence (`session/`)

`$HOME/.zttp/sessions/<cwd_sha256>/<session_id>/` carries
`meta.json`, `workspace.txt`, and append-only `events.jsonl`. `--resume`
reconstructs the transcript; `--fork` branches with `parent_id`;
`--continue` is an alias for `--resume`. `$ZTTP_SESSIONS_DIR`
overrides the root (used by tests).

The journal (schema version 4) is a checksummed append-only frame stream. Raw entries remain
the authority for ledgers, proof state, and patch-chain verification. Context
compaction writes a typed checkpoint and changes only the provider-visible
projection. Resume and fork reconstruct that projection without discarding its
raw ancestry. Journals of any other schema version are rejected instead of guessed or migrated.

### Request budgets and compaction

Every provider request is assembled as a provider-neutral snapshot before
transport. The budget records system, tools, active history, transient text,
framing, wire bytes, response reserve, and the model-specific hard limit.
Normal requests target at most 40,000 estimated input tokens by default. A
request over that target compacts safe older turns before transport; protected
current input can cross the soft target only when it still fits the hard limit.
Provider `PromptTooLong` recovery compacts and retries the same pending model
call once, without restarting the turn or repeating tool effects.

`/compact [instructions]` runs the same model-backed controller manually. The
active model receives one standalone summary request with no tools and no
normal transcript. The summary is validated, file facts are appended by the
host, and the checkpoint commits before the active projection changes.

Compaction policy loads from built-in defaults, then
`$HOME/.zttp/settings.json`, then `<cwd>/.zttp/settings.json`:

```json
{
  "compaction": {
    "enabled": true,
    "maxInputTokens": 40000,
    "reserveTokens": 16384,
    "keepRecentTokens": 20000
  }
}
```

Unknown keys, malformed JSON, wrong types, and values outside the active
model's range reject the named settings file. This file accepts no credentials.

### CLI REPL

`zttp expert` runs a line-buffered CLI REPL for interactive work.
Natural-language lines go to the model; slash commands route to local
compiler tools, session management, skills, templates, and ledger export.
Non-interactive integrations use `--print` or `--mode json`.

Proof deltas remain in session events. Inspect them with `/ledger export <path>` or `zttp ledger`.

### Backends

`providers/local/` implements non-streaming Chat Completions for the exact
`LiquidAI/LFM2.5-2.6B-MLX-8bit` model. The default endpoint is
`http://127.0.0.1:8080`; `ZTTP_MLX_BASE_URL` accepts only credential-free HTTP
loopback roots. Readiness checks call `/health` and `/v1/models`. The adapter
prefers structured tool calls, strictly normalizes Liquid's raw tool envelope,
discards reasoning fields, and never retries another provider.

`providers/deepseek/` implements the same non-streaming Chat Completions shape
as the local adapter, over HTTPS with a bearer key. `providers/chat_completions.zig`
holds the request body writer both share; what differs is the endpoint policy
(local requires a plain-HTTP loopback root, DeepSeek requires an HTTPS root
carrying no credential), authentication, and decoding. DeepSeek assigns its own
tool-call ids, so replay needs no request digest, and it emits no raw tool
envelope. `reasoning_content` and `reasoning` are discarded before capture.

The static registry tags every model with its provider. Local defaults to
`LiquidAI/LFM2.5-2.6B-MLX-8bit` and DeepSeek to `deepseek-v4-flash`. The Claude
and OpenAI providers were removed; a session stored under either needs
`--provider local` or `--provider deepseek` to resume.

Provider resolution is explicit launch flags, stored resume or fork identity,
then the current DeepSeek default. Cloud keys do not influence selection. New sessions
store provider and model identity; `/new` keeps the process provider and current
model. In-process resume refuses a different provider and leaves the current
session unchanged.

Model IDs select within the active provider and never change providers.
`--model` and `/model` both use the same exact registry lookup.
`/model` shows only the active provider's entries. A switch
lasts for the current session and applies the registry request budget.

The model client is a vtable (`loop.ModelClient = {context, request_fn}`), so
the loop stays provider-agnostic. `CannedClient` and `SequenceClient` exercise
the same boundary in tests without network access.

## CLI

See the top-level `README.md` for the full flag list. The ones specific
to pi:

```
--resume                 reload newest session for this cwd
--continue               alias for --resume
--session-id <id>        explicit session id
--fork <id>              branch an existing session
--no-session             ephemeral session (no persistence)
--no-persist-tool-output skip tool_result events in events.jsonl
--no-context-files       skip AGENTS.md / CLAUDE.md walk
--yes                    auto-approve all verified edits
--no-edit                auto-reject all verified edits
--tools {full,minimal}   tool preset (minimal = workspace read-only)
--provider <name>        local or deepseek for this launch
--model <id>             model registered for the active provider
--print <prompt>         one-shot, rendered text to stdout
--mode json              one-shot, NDJSON events to stdout (needs --print)
```

Flag interactions the parser enforces:

- `--resume` / `--continue` / `--session-id` / `--fork` are mutually
  exclusive; each picks a different session-selection strategy.
- `--yes` and `--no-edit` are mutually exclusive; they resolve the
  edit-approval policy to `auto_approve` and `auto_reject` respectively.
- `--mode json` requires `--print`; the JSON event stream only makes
  sense in one-shot mode.

The parser returns a distinct error variant for each collision so the
stderr message points at the exact bad combination.

Slash commands in the interactive REPL:

```
/help /quit
/new /resume /continue /fork /tree
/compact [instructions]
/model [<id>]
/skills /skill:<name>
/templates /template:<name> [args...]
/settings
/hotkeys /changelog
```

## Development

Run the pi test suite:

```
zig build test-expert-app
```

Run the full workspace suite:

```
zig build test
```

`test-expert-app` includes the offline codegen replay, which fails when a
cassette no longer matches the live prompt or tool schemas. Editing
`expert_persona.zig`, any skill or example it embeds, or any tool's name,
description, or input schema makes every cassette stale at once. Re-recording
is a live run and is documented in
[Cassette Recording](../../docs/internals/cassette-recording.md), with the
command for DeepSeek (the default provider and the headline) and a local MLX
server.

Add a skill:

1. Create `packages/pi/src/skills/<name>.md` with YAML frontmatter
   carrying `name` and `description`, then the body.
2. Add `@embedFile("<name>.md")` to the `embedded_sources` array in
   `packages/pi/src/skills/catalog.zig`.
3. Rebuild. `/skills` will list it, `/skill:<name>` will invoke it.

Add a tool:

1. Write `packages/pi/src/tools/<name>.zig` exporting `pub const tool: ToolDef = .{ ... }`.
   Set its mandatory `effect` to the strongest effect it can perform:
   `analyze`, `read_workspace`, `execute_process`, `persist_agent_state`,
   or `write_workspace`.
2. `try reg.register(allocator, <name>.tool)` in `app.zig:buildRegistry`.
3. Add a `"<name>"` line to the `expected_names` array in the
   `buildRegistry` test, and the prompt dispatch guide at the top of
   `expert_persona.zig`.
4. Rebuild. Model calls reject `write_workspace`. Model-mediated source writes must use the
   synthetic `propose_change_set` tool so aggregate proof and the approval
   policy run before the workspace transaction commits.

## Deferred

**Phase 5 (structured `ToolResult` split).** Deliberately skipped. The
current `ToolResult.body` is JSON that Claude reads natively; splitting
into `{llm_text, ui_payload}` would lose structure the model already
uses. Reopen if a future UI needs a typed payload for rendering.

## See also

- [../../README.md](../../README.md) - repository overview; pi is
  linked from the zts CLI section.
- [../../docs/internals/architecture.md](../../docs/internals/architecture.md) - how
  `pi_app` fits alongside `zts`, `zttp`, and `zttp-runtime`.
- [../../docs/internals/zts-expert-contract.md](../../docs/internals/zts-expert-contract.md)
  - the v1 JSON contract for the `zts` tool commands pi invokes.

## Contract gate and the baseline instrument

Every model tool call is graded against its declared `input_schema` before it
runs. Six checks in cost order: declared name, JSON parse, object shape,
required parameters present, no undeclared parameter, type match, enum
membership.

The gate observes. It never blocks, retries, or rewrites a call, and its
verdict stays separate from the compiler veto and from the tool's own execution
result. The two signals are independent on purpose: a call can satisfy a schema
and still fail when it runs.

Records carry tool names, counts, enums, hashes, and booleans. They never carry
prompt text, tool-argument text, or paths.

```sh
zttp expert --gate-log /tmp/gate.jsonl
```

A niche is the pair of a task class and a hash over the sorted tool
schemas, so a schema change starts a new niche instead of silently invalidating
the history of the old one.
