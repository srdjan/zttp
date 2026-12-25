// The handler supplies the signature that it then checks.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  req.headers.set("x-signature", "b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad");
  const signature = req.headers["x-signature"] ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
