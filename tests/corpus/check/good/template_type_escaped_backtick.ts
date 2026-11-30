// Proves: an escaped backtick stays inside a template literal type part, because \` is in the closed escape set (docs/ts-restrictions.md ZTS013 row).
type T = `a\`b`;

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "a`b";
    return Response.json({ out: s });
}
