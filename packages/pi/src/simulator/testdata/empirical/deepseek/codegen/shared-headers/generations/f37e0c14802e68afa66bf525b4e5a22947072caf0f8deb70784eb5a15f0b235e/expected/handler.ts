type Guard<T> = Proof<T, "state_isolated">;

export function handler(req: Request): Guard<Response> {
  const init = { headers: { "cache-control": "no-store" } };

  if (req.method === "GET" && req.path === "/a") {
    return Response.text("a", init);
  }

  if (req.method === "GET" && req.path === "/b") {
    return Response.text("b", init);
  }

  return Response.text("not found", { ...init, status: 404 });
}
