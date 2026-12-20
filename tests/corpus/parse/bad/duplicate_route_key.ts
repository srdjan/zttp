// Proves: a route table that names one key twice is refused at parse time, so a later handler cannot silently replace an earlier one (ZTS033).
import { routerMatch } from "zttp:router";

function postA(req: Request): Response {
    return Response.json({ route: "a" });
}

function postB(req: Request): Response {
    return Response.json({ route: "b" });
}

const routes = { "POST /a": postA, "POST /a": postB };

function handler(req: Request): Proof<Response, "state_isolated"> {
    const found = routerMatch(routes, req);
    if (found !== undefined) {
        return found.handler(req);
    }
    return Response.text("Not Found", { status: 404 });
}
