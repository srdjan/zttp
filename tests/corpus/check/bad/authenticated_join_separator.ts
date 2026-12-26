// The sender selects the separator of the signed array, so the payload is not fixed.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const sig = req.headers.get("x-signature") ?? "";
  const sep = req.headers.get("x-sep") ?? "";
  const ok = verifyWebhookSignature(["a", req.body ?? ""].join(sep), secret, sig);
  if (!ok) {
    return Response.json({ error: "bad" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
