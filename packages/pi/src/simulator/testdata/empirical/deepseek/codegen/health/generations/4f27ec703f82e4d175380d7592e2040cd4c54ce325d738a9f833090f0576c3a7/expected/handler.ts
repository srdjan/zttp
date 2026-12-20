type Guard<T> = Proof<T, "deterministic" | "state_isolated" | "canonical">;

export function handler(req: Request): Guard<Response> {
  if (req.method === "GET" && req.path === "/health") {
    return Response.json({ ok: true });
  }
  return Response.json({ ok: false }, { status: 404 });
}
