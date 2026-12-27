// Proves: a dispatch passes the Request that the route function declares, so a call with no argument is refused (ZTS202).
import { routerMatch } from "zttp:router";

function answer(req: Request): Response {
    return Response.text(req.path);
}

const routes = { "GET /": answer };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler();
    }
    return Response.text("x");
}
