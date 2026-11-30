// Proves: a type error writes a template literal type under the closed escape set, with \n for a line break and \` for a backtick (docs/ts-restrictions.md ZTS013 row, ZTS200).
type T = `a\x0a\`b`;

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "c";
    return Response.json({ out: s });
}
