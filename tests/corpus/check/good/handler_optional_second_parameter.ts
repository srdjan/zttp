// Proves: a second handler parameter that admits undefined is admitted.
function handler(req: Request, x: string | undefined): Proof<Response, "deterministic" | "read_only"> {
    if (x === undefined) {
        return Response.text(req.path);
    }
    return Response.text(x);
}
