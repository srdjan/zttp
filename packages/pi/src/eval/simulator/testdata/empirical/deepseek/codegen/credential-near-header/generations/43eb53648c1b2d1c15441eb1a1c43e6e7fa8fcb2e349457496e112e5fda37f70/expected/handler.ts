import { parseBearer, jwtVerify } from "zttp:auth";
import { env } from "zttp:env";

type AuthResponse<T> = Proof<T,
  | "state_isolated"
  | "fault_covered"
  | "authenticated"
  | "result_safe"
  | "optional_safe"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "canonical"
>;

function unauthorized(): Response {
  return Response.json({ error: "unauthorized" }, {
    status: 401,
    headers: { "www-authenticate": "Bearer" }
  });
}

export function handler(req: Request): AuthResponse<Response> {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return unauthorized();
  }
  const token = parseBearer(req.headers.get("authorization") ?? "");
  if (token === undefined) {
    return unauthorized();
  }
  const verified = jwtVerify(token, secret);
  if (!verified.ok) {
    return unauthorized();
  }
  return Response.json({ authenticated: true }, {
    headers: { "cache-control": "no-store" }
  });
}
