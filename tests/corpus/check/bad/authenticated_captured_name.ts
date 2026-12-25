// The callback reads `open`, a header, and not the result of the check.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { match, P } from "zttp:core";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const open = req.headers["x-open"] === "1";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  return match(ok)
    .with(P.boolean, (_passed) => {
      if (open) {
        return Response.json({ open: true });
      }
      return Response.json({ error: "bad signature" }, { status: 401 });
    })
    .exhaustive();
}
