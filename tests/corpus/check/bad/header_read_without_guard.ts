// Proves: a header can be absent, so a read on its value without a check is refused (ZTS309).

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const tenant = req.headers["x-tenant"];
  return Response.json({ size: tenant.length });
}
