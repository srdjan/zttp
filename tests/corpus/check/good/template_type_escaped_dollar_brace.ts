// Proves: an escaped dollar before a brace is literal text in a template literal type, because \$ is in the closed escape set (docs/ts-restrictions.md ZTS013 row).
type T = `a\${x}`;

function handler(req: Request): Proof<Response, "deterministic"> {
    const s: T = "a${x}";
    return Response.json({ out: s });
}
