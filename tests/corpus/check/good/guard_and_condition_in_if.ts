// Proves: the then branch of `x !== undefined && y` reads `x` as present.
import { cacheGet } from "zttp:cache";

function handler(req: Request): Proof<Response, "optional_safe"> {
    const x = cacheGet("items", "x");
    const y = req.method === "GET";
    if (x !== undefined && y) {
        return Response.json({ n: x.length + 1 });
    }
    const header = req.headers.get("x-first");
    if (header !== undefined && y) {
        return Response.json({ n: header.length + 1 });
    }
    return Response.text("none");
}
