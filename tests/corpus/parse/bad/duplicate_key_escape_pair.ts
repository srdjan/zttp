// Proves: two keys that decode to the same text are one key, so the escaped spelling of a key is refused as a duplicate (ZTS033).
function handler(req: Request): Response {
    const o = { "a b": 1, "a\u0020b": 2 };
    return Response.json(o);
}
