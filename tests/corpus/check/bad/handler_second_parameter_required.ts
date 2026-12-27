// Proves: the runtime passes the handler one argument, so a second parameter that does not admit undefined is refused (ZTS203).
function handler(req: Request, title: string): Proof<Response, "deterministic"> {
    return Response.text(title.toUpperCase());
}
