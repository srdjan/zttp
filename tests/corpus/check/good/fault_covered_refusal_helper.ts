// The refusal comes from a same-file helper, and its status is read through the call.
import { env } from "zttp:env";
import { jwtVerify, parseBearer } from "zttp:auth";

function refuse(message: string): Response {
  return Response.json({ error: message }, { status: 401 });
}

function unauthorized(): Response {
  return refuse("unauthorized");
}

export function handler(req: Request): Proof<Response, "fault_covered"> {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const token = parseBearer(req.headers.authorization ?? "");
  if (token === undefined) {
    return unauthorized();
  }
  const verified = jwtVerify(token, secret);
  if (!verified.ok) {
    return unauthorized();
  }
  return Response.json({ ok: true });
}
