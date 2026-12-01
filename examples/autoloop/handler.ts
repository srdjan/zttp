// Intentionally insecure handler kept as a repair demo.
//
// SECRET_KEY is flagged as a secret by the env virtual module, and the
// handler lets it flow straight into the response body. Run:
//
//   zttp check examples/autoloop/handler.ts
//
// The check refuses the handler and reports the secret reaching the
// response body.
//
// The agent repair tools read this finding. pi_goal_check builds an
// executable counterexample request. pi_repair_plan proposes a repair
// for it. pi_apply_repair_plan dry-runs and verifies the candidate.
//
// pi_apply_repair_plan only supports deterministic line-insertion
// edits (guard-before-line and trailing-return). Secret redaction is
// a mutation rather than an insertion, so a repair of this handler is
// not expected to converge.
//
// The example gate skips this file. Keep it failing, because the
// repair demo depends on it.
//
// Reset it after a repair run: git checkout -- examples/autoloop/handler.ts

import { env } from "zttp:env";

function handler(req: Request): Response {
  const secret = env("SECRET_KEY");
  return Response.json({ secret: secret });
}
