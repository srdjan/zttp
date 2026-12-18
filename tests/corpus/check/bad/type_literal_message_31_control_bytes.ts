// Proves: a type error writes a string literal type of 31 control bytes in full under the closed escape set (docs/ts-restrictions.md ZTS013 row) (ZTS200).
function handler(req: Request): Proof<Response, "deterministic"> {
    const s: "c" = "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01";
    return Response.json({ out: s });
}
