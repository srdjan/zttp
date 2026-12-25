import { parseBearer, jwtVerify } from "zttp:auth";
import { env } from "zttp:env";

type Guard<T> = Proof<T,
  | "state_isolated"
  | "fault_covered"
  | "optional_safe"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "canonical"
>;

export function handler(req: Request): Guard<Response> {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return Response.json({ authenticated: false }, { status: 401, headers: { "www-authenticate": "Bearer" } });
  }
  const token = parseBearer(h(req, "authorization", ""));
  if (token === undefined) {
    return Response.json({ authenticated: false }, { status: 401, headers: { "www-authenticate": "Bearer" } });
  }
  const verified = jwtVerify(token, secret);
  if (!verified.ok) {
    return Response.json({ authenticated: false }, { status: 401, headers: { "www-authenticate": "Bearer" } });
  }
  return Response.json({ authenticated: true }, { headers: { "cache-control": "no-store" } });
}
