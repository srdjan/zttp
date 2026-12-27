// Proves: a bare return is refused when the return type is a type parameter, which can be a type with no undefined (ZTS204).
function same<T>(x: T): T {
    return;
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text(same("a").toUpperCase());
}
