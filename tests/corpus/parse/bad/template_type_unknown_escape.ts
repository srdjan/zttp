// Proves: a template literal type with an escape outside the closed set is refused like a value literal (docs/ts-restrictions.md row "An escape outside the closed set", ZTS013).
type T = `a\q`;

function handler(req: Request): Response {
    return Response.text("ok");
}
