// Proves: a callback body with no return gives undefined, so the result does not fit the declared array type.
function handler(req: Request): Proof<Response, "deterministic"> {
    const xs: number[] = [1, 2].map((x) => {
        range(x);
    });
    return Response.json({ xs: xs });
}
