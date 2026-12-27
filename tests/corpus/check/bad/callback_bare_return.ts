// Proves: a bare return in a callback gives undefined, so the result does not fit the declared array type.
function handler(req: Request): Proof<Response, "deterministic"> {
    const xs: number[] = [1, 2].map((x) => {
        if (x === 1) {
            return x;
        }
        return;
    });
    return Response.json({ xs: xs });
}
