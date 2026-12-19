// Proves: an if/else that returns on both arms narrows like a single return.
function pick(c: boolean, y: string | undefined): number {
    if (y === undefined) {
        if (c) {
            return 1;
        } else {
            return 2;
        }
    }
    return y.length;
}

function handler(req: Request): Response {
    return Response.json({ n: pick(true, "ab") });
}
