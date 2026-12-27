import { env } from "zttp:env";
import { jwtVerify, parseBearer } from "zttp:auth";

export function handler(req: Request): Proof<Response,
  | "authenticated"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "state_isolated"
  | "result_safe"
  | "optional_safe"
  | "canonical"
> {
  const authorization = req.headers.get("authorization");
  if (authorization === undefined) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  const token = parseBearer(authorization);
  if (token === undefined) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  const verified = jwtVerify(token, secret, "HS256");
  if (!verified.ok) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  return Response.json({ authenticated: true });
}
