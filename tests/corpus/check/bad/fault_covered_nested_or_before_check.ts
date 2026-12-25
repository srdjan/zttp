// A request to /health gets a 200 and the guard never reads the bad signature.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "fault_covered"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers.get("x-signature") ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (req.path === "/health" || !(!ok || req.method !== "POST")) {
    return Response.json({ received: true });
  }
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ received: true });
}
