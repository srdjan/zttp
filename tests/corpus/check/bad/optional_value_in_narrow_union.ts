// Proves: an optional string is not assignable to a union that does not hold undefined (ZTS204).

type Guardrails<T> = Proof<T, "result_safe">;

function widen(value: string | undefined): string | number {
  return value;
}

function handler(req: Request): Guardrails<Response> {
  return Response.json({ tenant: widen(req.headers.get("x-tenant")) });
}
