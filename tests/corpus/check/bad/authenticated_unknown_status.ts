// The status of the refusal comes from a parameter, so the analysis cannot read it.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

function refuse(status: number): Response {
  return Response.json({ error: "refused" }, { status: status });
}

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return refuse(401);
  }
  return Response.json({ ok: true });
}
