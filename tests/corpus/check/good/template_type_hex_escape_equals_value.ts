// Proves: a template literal type is decoded like a value literal: \xNN is in the closed escape set (docs/ts-restrictions.md ZTS013 row), so `a\x41` and "aA" are one type.
type T = `a\x41`;

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "aA";
    return Response.json({ out: s });
}
