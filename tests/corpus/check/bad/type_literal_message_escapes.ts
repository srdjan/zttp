// Proves: a type error writes a string literal type as a source literal under the closed escape set (docs/ts-restrictions.md ZTS013 row) (ZTS200).
function handler(req: Request): Proof<Response, "deterministic"> {
    const s: "c" = "a\nb\"q";
    return Response.json({ out: s });
}
