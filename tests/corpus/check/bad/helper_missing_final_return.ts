// Proves: a helper that can fall off its end is refused when its return type does not admit undefined (ZTS302).
function route(req: Request): Response {
    if (req.path === "/") {
        return Response.text("ok");
    }
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return route(req);
}
