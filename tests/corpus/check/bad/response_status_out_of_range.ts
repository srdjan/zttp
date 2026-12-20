// Proves: a literal status outside 100 to 599 in a Response helper init is refused, because the runtime sends 500 for it and the contract would record the written number (ZTS203).
function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, { status: 700 });
}
