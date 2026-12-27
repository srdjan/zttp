// Proves: a bare return is refused when the helper return type does not admit undefined (ZTS204).
function title(path: string): string {
    if (path === "/") {
        return "home";
    }
    return;
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text(title(req.path).toUpperCase());
}
