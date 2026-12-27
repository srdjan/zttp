// Proves: a route function takes one Request, so a second parameter that does not admit undefined is refused (ZTS203).
import { routerMatch } from "zttp:router";

function answer(req: Request, title: string): Response {
    return Response.text(title.toUpperCase());
}

const routes = { "GET /": answer };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req);
    }
    return Response.text("x");
}
