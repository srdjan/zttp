// Proves: a backslash before a real newline in a type string literal is refused like a value literal (docs/ts-restrictions.md row "A backslash before a real newline", ZTS045).
type T = "a\
b";

function handler(req: Request): Response {
    return Response.text("ok");
}
