// Proves: a generic parameter named like an ambient type is refused at the name with ZTS019 (docs/ts-restrictions.md, the ZTS019 row).
function pick<string>(x: number): number {
    return x;
}
function handler(req: Request): Response {
    return Response.text("ok");
}
