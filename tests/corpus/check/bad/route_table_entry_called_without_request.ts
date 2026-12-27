// Proves: a call of a route table entry passes the Request that the function declares, so a call with no argument is refused (ZTS202).
function answer(req: Request): Response {
    return Response.text(req.path);
}

const routes = { "GET /": answer };

function handler(req: Request): Proof<Response, "state_isolated"> {
    return routes["GET /"]();
}
