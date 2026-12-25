// A POST request with a bad signature gets a 200, so the failed check has no refusal.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "fault_covered"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers.get("x-signature") ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (ok || req.method === "POST") {
    return Response.json({ received: true });
  }
  return Response.json({ error: "bad signature" }, { status: 401 });
}
