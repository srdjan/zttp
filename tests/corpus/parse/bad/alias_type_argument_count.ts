// Proves: a reference to a declared alias with the wrong number of type arguments is refused at the alias name (ZTS210).
type Box<T> = { value: T };
function handler(req: Box<number, string>): Response {
    return Response.text("ok");
}
