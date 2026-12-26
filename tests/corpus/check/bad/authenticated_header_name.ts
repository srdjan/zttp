// The request path selects the header that holds the signature.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const name = req.path;
  const sig = req.headers.get(name) ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, sig);
  if (!ok) {
    return Response.json({ error: "bad" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
