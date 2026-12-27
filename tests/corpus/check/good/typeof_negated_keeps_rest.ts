// Proves: the then branch of `typeof x !== "string"` reads the other members of the union.
function double(x: string | number): number {
    if (typeof x !== "string") {
        const n: number = x;
        return n + n;
    }
    return x.length;
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ n: double(req.path) });
}
