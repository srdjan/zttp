// Proves: a value of a type parameter can be a string, so typeof keeps it on both sides of the test.
function pick<T>(value: T | "a" | number): "a" | "none" {
    if (typeof value === "string") { return value; }
    return "none";
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ out: pick<string>(req.path) });
}
