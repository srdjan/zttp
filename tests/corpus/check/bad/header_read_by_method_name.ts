// Proves: the runtime stores no request header with the name of a method, so a read by such a name is refused (ZTS201).

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const name = "get";
  const value: string | undefined = req.headers[name];
  return Response.json({ present: value !== undefined });
}
