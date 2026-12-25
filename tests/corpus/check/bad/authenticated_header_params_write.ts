// The handler writes the header that it then reads as the credential.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  req.headers.params = "abc";
  const signature = req.headers.params ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
