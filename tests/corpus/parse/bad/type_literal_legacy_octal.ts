// Proves: a legacy octal number type is refused like a value literal (docs/ts-restrictions.md row "A legacy octal literal", ZTS012).
type T = 017 | 2;

function handler(req: Request): Response {
    return Response.text("ok");
}
