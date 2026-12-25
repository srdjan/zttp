const init = { headers: { "cache-control": "no-store" } };

export function handler(req: Request): Response {
  if (req.method === "GET" && req.path === "/a") {
    return Response.text("a", init);
  }
  if (req.method === "GET" && req.path === "/b") {
    return Response.text("b", init);
  }
  return Response.text("not found", { status: 404 });
}
