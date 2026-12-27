import { apiToken, displayName } from "./lib/settings.ts";

type Guard<T> = Proof<T, "no_secret_leakage">;

export function handler(_request: Request): Guard<Response> {
  if (apiToken() === undefined) {
    return Response.json({ error: "service unavailable" }, { status: 503 });
  }
  return Response.json({ name: displayName() });
}
