import { jwtVerify, parseBearer } from "zttp:auth";
import { env } from "zttp:env";

type AuthResponse<T> = Proof<T,
  | "state_isolated"
  | "authenticated"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "canonical"
>;

export function handler(req: Request): AuthResponse<Response> {
  const secret = env("JWT_SECRET");
  const authorization = req.headers.get("authorization") ?? "";
  const token = parseBearer(authorization);
  if (secret !== undefined) {
    if (token !== undefined) {
      const verified = jwtVerify(token, secret);
      if (verified.ok) {
        return Response.json({ authenticated: true });
      }
    }
  }
  return Response.json({ error: "unauthorized" }, { status: 401 });
}
