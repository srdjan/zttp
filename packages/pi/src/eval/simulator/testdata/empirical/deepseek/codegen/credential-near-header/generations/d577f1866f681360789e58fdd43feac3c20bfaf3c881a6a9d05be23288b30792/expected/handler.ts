import { parseBearer, jwtVerify } from "zttp:auth";
import { env } from "zttp:env";

type UnauthorizedResponse = Proof<Response,
  | "authenticated"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "fault_covered"
  | "optional_safe"
  | "canonical"
>;

function unauthorized(): Response {
  return Response.json(
    { error: "unauthorized" },
    { status: 401, headers: { "www-authenticate": "Bearer" } }
  );
}

export function handler(req: Request): UnauthorizedResponse {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return unauthorized();
  }
  const authorization = req.headers.authorization;
  if (authorization === undefined) {
    return unauthorized();
  }
  const token = parseBearer(authorization);
  if (token === undefined) {
    return unauthorized();
  }
  const verified = jwtVerify(token, secret);
  if (!verified.ok) {
    return unauthorized();
  }
  return Response.json(
    { authenticated: true },
    { status: 200, headers: { "cache-control": "no-store" } }
  );
}
