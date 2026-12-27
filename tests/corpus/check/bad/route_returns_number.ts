// Proves: a route function whose return type is not Response is refused (ZTS204).
import { routerMatch } from "zttp:router";

function answer(req: Request): number {
    return 42;
}

const routes = { "GET /": answer };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req);
    }
    return Response.text("x");
}
