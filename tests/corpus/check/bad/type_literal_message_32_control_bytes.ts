// Proves: a type error writes a string literal type of 32 control bytes, longer than the message buffer, as its escaped first bytes and an ellipsis (ZTS200).
function handler(req: Request): Proof<Response, "deterministic"> {
    const s: "c" = "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01";
    return Response.json({ out: s });
}
