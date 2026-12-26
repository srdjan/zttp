// A record holds a function value, so a call can be hidden from the analysis.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

function count(): number {
  return 1;
}

const steps = { count: count };

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers.get("x-signature") ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
