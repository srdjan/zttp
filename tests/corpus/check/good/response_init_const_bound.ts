// Proves: an unannotated const init with a hyphenated header name passes every stage.
const init = { headers: { "cache-control": "no-store" } };

function handler(req: Request): Proof<Response, "deterministic"> {
    if (req.url === "/a") {
        return Response.text("a", init);
    }
    return Response.text("b", init);
}
