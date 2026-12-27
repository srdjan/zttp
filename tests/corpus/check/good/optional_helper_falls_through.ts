// Proves: a helper typed string | undefined can fall off its end, and the caller guards the result.
function title(path: string): string | undefined {
    if (path === "/") {
        return "home";
    }
}

function show(label: string | undefined): Response {
    if (label === undefined) {
        return Response.text("none");
    }
    return Response.text(label);
}

function handler(req: Request): Proof<Response, "deterministic" | "read_only"> {
    return show(title(req.path));
}
