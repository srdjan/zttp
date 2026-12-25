// No path of the handler holds the write in `record`, so its place is not known.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";

function record(key: string): number {
  return cacheIncr("webhooks", key);
}

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
