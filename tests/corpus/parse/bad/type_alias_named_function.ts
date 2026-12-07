// Proves: a lexer keyword as a type alias name is refused at the name with ZTS067 (docs/ts-restrictions.md, the ZTS067 row).
type function = number;
function handler(req: Request): Response {
    return Response.text("ok");
}
