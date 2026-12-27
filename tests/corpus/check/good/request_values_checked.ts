// Proves: a checked query value and a checked header are strings, also through a name for the headers.

type Guardrails<T> = Proof<T, "result_safe" | "optional_safe">;

function handler(req: Request): Guardrails<Response> {
  const headers = req.headers;
  const tenant = headers["x-tenant"] ?? "none";
  const agent = headers.get("User-Agent") ?? "none";
  const search = req.query.search;
  if (search === undefined) {
    return Response.json({ tenant: tenant, agent: agent });
  }
  return Response.json({ tenant: tenant, agent: agent, search: search.trim() });
}
