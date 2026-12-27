// Proves: a handler whose first parameter does not accept a Request is refused (ZTS203).
function handler(req: { title: string }): Proof<Response, "deterministic"> {
    return Response.text(req.title.toUpperCase());
}
