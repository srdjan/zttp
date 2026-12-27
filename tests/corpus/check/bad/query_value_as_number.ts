// Proves: a query value is a string or absent, so a number annotation is refused (ZTS200).

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const page: number = req.query.page;
  return Response.json({ next: page + 1 });
}
