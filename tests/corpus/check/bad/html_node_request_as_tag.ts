// `h` builds an HTML node and does not read a request header. The first argument must be a tag or a component function.
import { parseBearer } from "zttp:auth";

export function handler(req: Request): Proof<Response, "state_isolated"> {
  const token = parseBearer(h(req, "authorization", ""));
  if (token === undefined) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
