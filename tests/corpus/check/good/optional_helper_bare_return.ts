// Proves: a bare return is admitted when the return type admits undefined, also through an alias.
type Label = string | undefined;

function title(path: string): Label {
    if (path === "/") {
        return "home";
    }
    return;
}

function handler(req: Request): Proof<Response, "deterministic" | "read_only"> {
    const label = title(req.path);
    if (label === undefined) {
        return Response.text("none");
    }
    return Response.text(label);
}
