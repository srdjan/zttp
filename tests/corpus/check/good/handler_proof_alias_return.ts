// Proves: a Response behind a proof alias meets the handler return rule.
type Stable<T> = Proof<T, "deterministic" | "read_only">;

function handler(req: Request): Stable<Response> {
    return Response.text(req.path);
}
