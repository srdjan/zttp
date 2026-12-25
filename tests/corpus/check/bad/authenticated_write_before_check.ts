// The counter moves for a request that the handler refuses.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  const count = cacheIncr("webhooks", "seen");
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ count: count });
}
