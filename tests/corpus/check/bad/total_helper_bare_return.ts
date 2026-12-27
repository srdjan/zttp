// Proves: a "total" capsule on a helper does not admit a bare return (ZTS204).
function title(req: Request): Proof<string, "total"> {
    if (req.path === "/") {
        return "ok";
    }
    return;
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text(title(req).toUpperCase());
}
