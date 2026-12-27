// Proves: an early return on `a === undefined && b === undefined` proves neither name (ZTS309).
function handler(req: Request): Proof<Response, "optional_safe"> {
    const a = req.headers.get("x-first");
    const b = req.headers.get("x-second");
    if (a === undefined && b === undefined) {
        return Response.text("missing");
    }
    return Response.json({ n: a.length });
}
