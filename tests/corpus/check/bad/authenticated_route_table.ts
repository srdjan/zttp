// A route function is outside the paths of the handler, so the analysis cannot place its write.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { cacheIncr } from "zttp:cache";
import { routerMatch } from "zttp:router";

function accept(_req: Request): Response {
  const count = cacheIncr("webhooks", "accepted");
  return Response.json({ count: count });
}

const routes = { "POST /hook": accept };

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
  return found.handler(req);
}
