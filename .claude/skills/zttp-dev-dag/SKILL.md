---
name: zttp-dev-dag
description: Use when you edit docs/plan_dag.md, add a plan unit to it, change a unit status, audit its dependencies, or run the zed-dev-dag viewer for ZTTP. Holds the ZTTP rules that replace parts of the gotai:zed-dev-dag plugin skill.
---

# ZTTP rules for the plan DAG

First load the `gotai:zed-dev-dag` plugin skill. It gives the file format, the status prefixes, the
two-part dependency audit, and the viewer commands. The rules below replace its rules where
they disagree.

## Authority

The owner approved `docs/plan_dag.md` as the authority on 2026-11-29. It owns the status,
dependencies, and next action of each active plan unit.
The plan files under `docs/plans/` keep the unit specifications: scope, gates, and budgets.
When a unit is done, add its result row to the Progress table of its plan file.
Do not copy status or dependencies into a plan file or `docs/roadmap.md`.

The lead (the Opus session) is the steward of `docs/plan_dag.md`. An implementer does not
edit it.

## Rings and ids

One ring is one plan: `FR` (Foundation reset), `W2` (Post-reset Wave 2), and `W3` (Wave 3
backlog). An id is the ring prefix and the plan unit name, for example `FR-T1a`. Keep the unit
name that the plan uses.

Do not add Wave 1 or a closed plan. Their records are in their plan files.

## Status and commits

- `Done:` means the unit is committed on local `main` after `bash scripts/verify.sh` passed.
  Do not push.
- `Verified:` means the lead review passed and the commit is pending.
- Commit each unit on its own. Do not batch the commits of a wave.
- `Blocked [D-xx]:` names the open owner decision that holds the unit.
- `Deferred:` marks backlog that no plan schedules.

## Columns

- Size is the plan budget in tool calls, or the plan cost (`S` to `L`). Write `design`,
  `measure`, `review`, or `docs` when the plan gives no budget. Do not estimate a number.
- Hard is `yes` when the plan marks the unit "design". Such a unit needs a written design and
  a Fable and Codex astra review before dispatch.
- Files lists the tracked paths that the plan names for the unit. Check each path with
  `git ls-files`.

## Verification rules

- The committed mutant gates replace the line coverage rule:
  `zig build test-analyzer-mutants` and `zig build test-proof-checker-mutants`.
- The 1x to 8x scaling rule applies only after `W3-SCALE` lands. Before that, apply the
  gates that the plan names for the unit.

## Audit

Run both parts of the audit after each edit to `docs/plan_dag.md`. Start the viewer from the
plugin skill directory. Do not copy viewer code or Node files into this repository.

```bash
VIEWER=$(command ls -1d ~/.claude/plugins/cache/gotai-skills/gotai/*/skills/zed-dev-dag/scripts/viewer/src/server.ts | tail -n 1)
node "$VIEWER" \
  --plan "$PWD/docs/plan_dag.md" --repo "$PWD" --port 4317 < /dev/null
/usr/bin/curl -sf http://127.0.0.1:4317/api/state < /dev/null \
  | node -e 'const s=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(s.problems);process.exit(s.problems.length>0?1:0)'
```

The structural part passes only when `problems` is empty.

The edges of an approved plan are owner decisions. When the semantic part finds a missing
edge, do not add it. Record it under "Audit findings" in `## Status`, with the
reason. Add the edge after the owner approves it.

Stop the viewer when the audit ends.
