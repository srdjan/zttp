// Proves: a specific route key before a more general `:name` key stays admitted.
import { routerMatch } from "zttp:router";

function postA(req: Request): Response {
    return Response.json({ route: "a" });
}

function postB(req: Request): Response {
    return Response.json({ route: "b" });
}

const routes = { "GET /users/me": postA, "GET /users/:id": postB };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req);
    }
    return Response.text("Not Found", { status: 404 });
}
