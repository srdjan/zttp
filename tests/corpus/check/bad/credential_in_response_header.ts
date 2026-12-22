// Proves: an authorization header labelled credential that reaches a response header is refused (ZTS401).
function handler(req: Request): Proof<Response, "deterministic"> {
    const auth = String(req.headers.authorization ?? "");
    return Response.json({ ok: true }, { headers: { "x-auth": auth } });
}
