// A spread in the signed array adds elements that the analysis cannot read.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const sig = req.headers.get("x-signature") ?? "";
  const parts = ["a", "b"];
  const ok = verifyWebhookSignature([...parts, req.body ?? ""].join(""), secret, sig);
  if (!ok) {
    return Response.json({ error: "bad" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
