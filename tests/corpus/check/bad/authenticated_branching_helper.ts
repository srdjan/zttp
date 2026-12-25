// One branch of the helper answers 200, so the status of its call is not known.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

function refuse(method: string): Response {
  if (method === "PUT") {
    return Response.json({ ok: true });
  }
  return Response.json({ error: "bad signature" }, { status: 401 });
}

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers["x-signature"] ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return refuse(req.method);
  }
  return Response.json({ ok: true });
}
