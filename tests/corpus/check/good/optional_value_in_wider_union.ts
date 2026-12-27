// Proves: an optional string is assignable to a union that holds string and undefined.

type Guardrails<T> = Proof<T, "result_safe" | "optional_safe">;

function widen(value: string | undefined): string | number | undefined {
  return value;
}

function handler(req: Request): Guardrails<Response> {
  const wide: string | number | undefined = widen(req.headers.get("x-tenant"));
  return Response.json({ tenant: wide ?? "none" });
}
