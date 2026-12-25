// The helper that answers a failed check returns 200, and the call does not hide it.
import { env } from "zttp:env";
import { jwtVerify } from "zttp:auth";

function accepted(): Response {
  return Response.json({ ok: true });
}

export function handler(req: Request): Proof<Response, "fault_covered"> {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "not configured" }, { status: 500 });
  }
  const verified = jwtVerify(req.headers.authorization ?? "", secret);
  if (!verified.ok) {
    return accepted();
  }
  return Response.json({ ok: true });
}
