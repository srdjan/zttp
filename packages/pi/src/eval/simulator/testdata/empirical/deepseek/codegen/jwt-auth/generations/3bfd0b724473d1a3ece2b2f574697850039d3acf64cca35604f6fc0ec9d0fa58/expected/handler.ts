import { jwtVerify, parseBearer } from "zttp:auth";
import { env } from "zttp:env";

type Guard<T> = Proof<T, "authenticated" | "no_secret_leakage" | "no_credential_leakage">;

function unauthorized(): Response {
  return Response.json({ error: "unauthorized" }, { status: 401 });
}

export function handler(req: Request): Guard<Response> {
  const secret = env("JWT_SECRET");
  if (secret === undefined) {
    return unauthorized();
  }
  const token = parseBearer(req.headers.authorization);
  if (token === undefined) {
    return unauthorized();
  }
  const verified = jwtVerify(token, secret);
  if (!verified.ok) {
    return unauthorized();
  }
  return Response.json({ authenticated: true });
}
