// Proves: a header name that is not an HTTP token in a Response helper init is refused (ZTS203).
function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, { headers: { "x a": "1" } });
}
