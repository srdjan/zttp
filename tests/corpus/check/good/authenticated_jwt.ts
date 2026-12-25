// A refusal can come from a same-file helper with a literal status.
import { env } from "zttp:env";
import { jwtVerify, parseBearer } from "zttp:auth";

function unauthorized(): Response {
  return Response.json({ error: "unauthorized" }, { status: 401 });
}

export function handler(req: Request): Proof<Response, "authenticated"> {
  const token = parseBearer(req.headers.authorization ?? "");
  if (token === undefined) {
    return unauthorized();
  }
  const verified = jwtVerify(token, env("JWT_SECRET") ?? "", "HS256");
  if (!verified.ok) {
    return unauthorized();
  }
  return Response.json({ ok: true });
}
