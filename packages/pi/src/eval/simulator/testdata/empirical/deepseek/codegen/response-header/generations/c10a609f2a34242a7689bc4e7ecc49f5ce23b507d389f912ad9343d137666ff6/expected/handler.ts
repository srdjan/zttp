export function handler(req: Request): Response {
  if (req.method === "GET" && req.url.includes("/status")) {
    return Response.json(
      { ok: true },
      {
        headers: {
          "access-control-allow-origin": "https://app.example.com",
        },
      },
    );
  }
  return Response.json({ ok: false }, { status: 404 });
}
