// Proves: a dispatch can pass a further argument that the route function declares with undefined, and a second route function can take only the Request.
import { routerMatch } from "zttp:router";

function list(req: Request, page: number | undefined): Response {
    return Response.json({ path: req.path, page: page ?? 1 });
}

function home(req: Request): Response {
    return Response.text(req.path);
}

const routes = { "GET /": home, "GET /items": list };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req, 2);
    }
    return Response.text("x");
}
