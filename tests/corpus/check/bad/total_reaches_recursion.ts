// Proves: `total` is refused for a function that calls a recursive function, directly or through a helper (ZTS500).
type Count = { value: number };

function loop(n: number): number {
    return loop(n);
}

function through(n: number): number {
    return loop(n);
}

export function direct(): Proof<Count, "total"> {
    return { value: loop(1) };
}

export function indirect(): Proof<Count, "total"> {
    return { value: through(1) };
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text("ok");
}
