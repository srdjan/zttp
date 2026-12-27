// Proves: a handler can ignore the request and declare no parameter.
function handler(): Proof<Response, "deterministic" | "read_only"> {
    return Response.text("ok");
}
