// Proves: a compound guard whose branch does not return proves nothing after the `if` (ZTS309).
function handler(req: Request): Proof<Response, "optional_safe"> {
    const a = req.headers.get("x-first");
    const b = req.headers.get("x-second");
    let missing = false;
    if (a === undefined || b === undefined) {
        missing = true;
    }
    return Response.json({ n: a.length + b.length, missing: missing });
}
