// Each request without a valid signature gets a refusal. The log line and the limit before the check are permitted.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";
import { logInfo } from "zttp:log";
import { rateCheck } from "zttp:ratelimit";

export function handler(req: Request): Proof<Response, "authenticated"> {
  logInfo("webhook", {});
  const limit = rateCheck("webhooks", 100, 60);
  if (!limit.ok) {
    return Response.json({ error: "too many requests" }, { status: 429 });
  }
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers.get("x-signature") ?? "";
  const sent = req.headers.get("x-timestamp") ?? "";
  const payload = [sent, ".", req.body ?? ""].join("");
  const ok = verifyWebhookSignature(payload, secret, signature);
  if (signature === "" || !ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  const count = cacheIncr("webhooks", "accepted");
  return Response.json({ count: count });
}
