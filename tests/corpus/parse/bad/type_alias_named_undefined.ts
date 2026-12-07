// Proves: an ambient type name cannot be redeclared as a type alias and reports ZTS019 (docs/ts-restrictions.md, the ZTS019 row).
type undefined = number;
function handler(req: Request): Response {
    return Response.text("ok");
}
