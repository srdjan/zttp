// Proves: a route key that an earlier `:name` key always matches first is refused, so its handler cannot be shadowed (ZTS311).
import { routerMatch } from "zttp:router";

function postA(req: Request): Response {
    return Response.json({ route: "a" });
}

function postB(req: Request): Response {
    return Response.json({ route: "b" });
}

const routes = { "POST /:x": postB, "POST /a": postA };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req);
    }
    return Response.text("Not Found", { status: 404 });
}
