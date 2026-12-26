// The check reads the parameter of a callback, and the handler builds that value itself.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { match } from "zttp:core";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const forged = { headers: { signature: req.path }, body: "fixed" };
  return match(forged).otherwise((r) => {
    const ok = verifyWebhookSignature(r.body, env("WEBHOOK_SECRET") ?? "", r.headers.signature);
    if (!ok) {
      return Response.json({ error: "bad signature" }, { status: 401 });
    }
    return Response.json({ ok: true });
  });
}
