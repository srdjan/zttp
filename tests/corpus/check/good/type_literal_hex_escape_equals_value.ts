// Proves: a type string literal is decoded like a value literal: \xNN is in the closed escape set (docs/ts-restrictions.md ZTS013 row), so "\x41" and "A" are one type.
type T = "\x41";

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "A";
    return Response.json({ out: s });
}
