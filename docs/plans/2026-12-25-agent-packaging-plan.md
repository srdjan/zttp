# Plan: `zttp init` prepares a project for the user's own agent (BET-2)

Status: approved 2026-12-25 with option (a) of Decisions 13 and 14. The live status of
each unit is in the [plan DAG](../plan_dag.md). BET-2 is in the
[product bets](../roadmap.md#product-bets).

## Goal

A developer runs `zttp init my-app`, starts their usual coding agent in that directory,
and gives it a task. The agent gets each compiler error after its edit, with no setup by
the developer.

## Findings

"Observed" means that a command ran on 2026-12-25.

1. Observed: `zttp init` writes no instructions for an agent. The README and the user
   guide do not say how to start one.
2. Observed: Claude Code with `claude-sonnet-5-6` finished 17 and then 18 of the 18 corpus
   tasks. The harness supplied the instructions. In the two runs, 4 and 11 of the 18
   agents received the full profile from the `meta` operation.
3. Observed: the `meta` response is 61,036 bytes. In run 1, agents ran `zts check` 37 times
   and passed most tasks from its errors only. So a shorter profile needs no protocol
   change: a few lines of instructions and the checker errors are sufficient for the
   first unit.
4. Observed: a Claude Code hook that runs `zttp check` after an edit works. In one task
   with only the hook and no instructions, the first draft failed with ZTS001. The agent
   read the hook message, repaired the file, and finished in 4 turns and 9.4 s. This is
   one sample, in `../ZTTP-evidence/init-hook-2026-12-25/`.
5. The Claude Code documentation says that a `PostToolUse` hook shows its standard error
   to the agent only when it exits with 2. `zttp check` exits with 1 for an error and with
   2 for warnings only, so the hook must translate the exit code.
6. Observed: one `zttp check` of the starter project takes 0.04 s.

## Shape

`zttp init` writes three more files. It adds no command, flag, or protocol operation.

`AGENTS.md`:

```markdown
# Instructions for coding agents

This project uses zttp. A handler is written in a restricted TypeScript profile, and
`zttp check` decides what is correct.

- After each edit of a `.ts` file, run `zttp check` and correct every error. The task is
  complete only when it reports 0 errors.
- Add a test to `tests/handler.test.jsonl` for each new route, and run `zttp test`.
- Keep the `Proof<...>` type of the handler. Ask the user before you remove a property.
- These forms are refused: classes, `new`, `this`, `async`, `await`, `try`, `while`,
  `switch`, destructuring, template interpolation, regular expressions, `==`, `++`, and `+=`.
- Build a string with `["Hello, ", String(name)].join("")`.
- End each statement with a semicolon.
- `zttp describe-rule <code>` explains an error. `zttp modules` lists the imports.
```

The shipped file adds one sentence: `zttp expert` runs this check itself. The first rule
otherwise asks the expert for a check that its veto already makes.

`CLAUDE.md` holds one line, `@AGENTS.md`, because Claude Code reads that name.

`.claude/settings.json` holds the hook:

```json
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          {
            "type": "command",
            "command": "cd \"$CLAUDE_PROJECT_DIR\" && zttp check >&2; case $? in 0|2) exit 0 ;; *) exit 2 ;; esac"
          }
        ]
      }
    ]
  }
}
```

Observed exit codes of this command: 0 for a good file, 0 for warnings only, and 2 for an
error, for a missing directory, and when `zttp` is not on `PATH`. So a missing compiler is
visible to the agent and is not a silent pass.

An agent with no hook support reads the same instruction in `AGENTS.md`. For that agent the
check depends on the agent. `zttp build` and `zttp deploy` still refuse a wrong handler.

## Limits

- The hook runs after the write, so a refused file can stay on disk. `zttp expert` does not
  write a refused file. The documentation must state this difference.
- An agent can edit `zttp.json`, the `Proof` type, or the hook. The instructions forbid only
  the second. `git diff` and the review of the user find the others.
- The hook is a command in a settings file. The user must trust the directory in Claude Code.

## Units

The turn budget of each unit is not measured. PK-1 and PK-2 are small, so the lead can make
them directly.

| Unit | Files | Acceptance check |
| --- | --- | --- |
| PK-1: write the three files | `packages/runtime/src/init_command.zig`, `scripts/smoke-v1.sh` | `smoke-v1` runs `zttp init`, takes the command from `.claude/settings.json`, and runs it: exit 0 on the starter, exit 2 with ZTS203 on a wrong handler, exit 2 with no `zttp` on `PATH`. The case fails before the change. An existing target file is still refused, not replaced |
| PK-2: documentation | `README.md`, `docs/user-guide.md`, `docs/cli.md`, `STRATEGY.md`, `CHANGELOG.md`, `../ZTTP-WEBSITE` | `zig build test`; `deno task verify` in the website |
| PK-3: measure the shipped files | The harness in `../ZTTP-evidence/`, with the shipped files in place of its own instructions | Two runs of the 18 tasks; final pass, first draft pass, and time in the README of the evidence directory. The earlier results are 17 and 18 of 18 |

The order is PK-1, PK-3, PK-2, so that the documentation states measured results. The
recorded corpus does not run in a project from `zttp init`, so no re-record is expected.
The replay in `test-expert-app` must confirm it.

Correction of 2026-12-25: this plan first said that the three files are not in the prompt
of `zttp expert`. That is wrong. `zttp expert` loads `AGENTS.md` and `CLAUDE.md` from the
project, so a new project gives these instructions to the expert. The effect on the expert
model is not measured.

PK-2 changes one sentence of `STRATEGY.md`. It says now that the surface of the primary user
is `zttp expert`. The new text is: "The surface they touch is the agent that they already
use, or `zttp expert`".

The bet is complete only when an outside developer runs the check from their own agent in a
first session. No unit here proves that.

## Progress

| Unit | Result |
| --- | --- |
| PK-1 | `zttp init` writes the three files. The `smoke-v1` case fails with the old binary and passes with the new one |
| PK-3 | Two runs with only the three files: 18 and 16 of 18 final, 8 and 8 of 18 first drafts. The hook refused 59 of 147 runs, and no agent read the profile. The earlier harness instructions gave 17 and 18 of 18 final |
| PK-2 | The README, the user guide, the CLI reference, the strategy, and the changelog describe the files |

The two failures of PK-3, both in run 2:

- `sql-users`: the prompt names no route. The agent chose `GET /users`, and the hidden test calls `/`.
- `weather-egress`: the agent wrote a correct egress policy, but `zttp test` ignored it. This is a product defect.

The defect: `packages/runtime/src/handler_instance.zig` compiles handler source with the strict check and
without the project policy. Observed: for a handler with a computed `fetch` URL and a policy that covers it,
`zttp check` and `zttp build` pass, and `zttp serve` and `zttp test` fail with ZTS602. The owner
approved the fix on 2026-12-25 (Decision 19 (a)). The runtime policy now holds the sections that
the project policy declares, and the runtime check reads them. The four tests that the agent
wrote for `weather-egress` pass with the fix.

## Owner decisions

The owner chose option (a) of Decisions 13 and 14 on 2026-12-25.

Decision 13: the scope of the files that `zttp init` writes.

- (a) Recommended: write the three files in every new project.
- (b) Write them only with a new flag, `--agent claude`. A developer who does not know the
  flag gets no fence.
- (c) Write only `AGENTS.md`. The check then depends on the agent.

Decision 14: authorize PK-1, PK-3, and PK-2.

- (a) Recommended: all three, with commits on local `main` and no push.
- (b) PK-1 and PK-3 only. The documentation waits for the results.
- (c) No build now.
