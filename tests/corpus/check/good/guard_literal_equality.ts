// Proves: a comparison with each literal of a union gives an optional string that union type.
type Mode = "full" | "short";

function width(mode: Mode): number {
    if (mode === "full") { return 80; }
    return 40;
}

function pick(mode: string | undefined): number {
    if (mode !== "full" && mode !== "short") { return 0; }
    return width(mode);
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    return Response.json({ n: pick(req.path) });
}
