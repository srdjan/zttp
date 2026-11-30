// Proves: a template literal type is decoded like a value literal: `a\x41` is the string "aA", so the five characters a\x41 do not match (docs/ts-restrictions.md ZTS013 row, ZTS200).
type T = `a\x41`;

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "a\\x41";
    return Response.json({ out: s });
}
