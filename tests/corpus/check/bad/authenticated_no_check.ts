// A comparison with a stored value is not a check that the property trusts.
import { env } from "zttp:env";

export function handler(req: Request): Proof<Response, "authenticated"> {
  if (req.headers["x-api-key"] !== env("API_KEY")) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  return Response.json({ ok: true });
}
