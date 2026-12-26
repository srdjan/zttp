// The handler matches a route table and does not call the route. The paths are still not complete.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { routerMatch } from "zttp:router";

function missing(_req: Request): Response {
  return Response.json({ error: "gone" }, { status: 404 });
}

const routes = { "POST /hook": missing };

export function handler(req: Request): Proof<Response, "authenticated"> {
  const secret = env("WEBHOOK_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const signature = req.headers.get("x-signature") ?? "";
  const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
  if (!ok) {
    return Response.json({ error: "bad signature" }, { status: 401 });
  }
  const found = routerMatch(routes, req);
  if (found === undefined) {
    return Response.json({ error: "not found" }, { status: 404 });
  }
  return Response.json({ ok: true });
}
