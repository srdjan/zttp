// Proves: a headers member with string values in a Response helper init passes every stage.
function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, { status: 201, headers: { "x-request-id": "r-1" } });
}
