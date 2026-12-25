// Webhook dispatch. The handler forwards each POST body to an upstream
// billing service with the caller's Idempotency-Key header. It sends one
// request for each call and does not retry: the upstream service must use the
// key to refuse a second charge.
//
// Run:
//   zttp serve examples/fetch/webhook.ts \
//     --outbound-host billing.example -p 3000
//
// Try it:
//   curl -X POST -H "Idempotency-Key: charge-abc-123" \
//        -d '{"amount":100}' http://localhost:3000/charge

import { fetch } from "zttp:fetch";

type WebhookProof<T> = Proof<T, "state_isolated" | "no_secret_leakage">;

function handler(req: Request): WebhookProof<Response> {
  if (req.path !== "/charge") {
    return Response.text("not found", { status: 404 });
  }
  const key = req.headers.get("idempotency-key");
  if (key === undefined) {
    return Response.text("idempotency-key header required", { status: 400 });
  }
  const body = req.text();
  const receipt = fetch("http://billing.example/charge", {
    method: "POST",
    headers: { "Idempotency-Key": key, "Content-Type": "application/json" },
    body: body,
  });
  if (!receipt.ok) {
    return Response.text("retry later", { status: 503 });
  }
  return Response.json(receipt.json());
}
