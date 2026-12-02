// Proves: a lexer keyword as a generic parameter name is refused at the name with ZTS067 (docs/ts-restrictions.md, the ZTS067 row).
function pick<if>(x: number): number {
    return x;
}
function handler(req: Request): Response {
    return Response.text("ok");
}
