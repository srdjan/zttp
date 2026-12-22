// Proves: a reserved header name in a Response helper init is refused, because the server owns it (ZTS203).
function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, { headers: { "transfer-encoding": "chunked" } });
}
