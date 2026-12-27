// Proves: header names are lowercase, so a read by a name with an uppercase letter is refused (ZTS201).

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const tenant = req.headers["X-Tenant"] ?? "none";
  return Response.json({ tenant: tenant });
}
