// Proves: a return only inside a for-of does not cover the path where the loop ends (ZTS302).
function pick(n: number): string {
    for (const i of range(n)) {
        if (i === 2) {
            return "two";
        }
    }
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text(pick(1));
}
