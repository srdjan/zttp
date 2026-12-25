// A `match` callback in an expression calls a helper that writes, before the check.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";
import { match } from "zttp:core";

function bump(key: string): number {
  return cacheIncr("webhooks", key);
}

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const seen = 1 + match(req.method)
    .with("DELETE", () => bump("deleted"))
    .otherwise(() => 0);
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature", seen: seen }, { status: 401 });
  }
  return Response.json({ count: bump("accepted") });
}
