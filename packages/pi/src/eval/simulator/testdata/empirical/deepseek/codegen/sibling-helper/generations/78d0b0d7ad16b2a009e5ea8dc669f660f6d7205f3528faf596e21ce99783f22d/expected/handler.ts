import { apiToken, displayName } from "./lib/settings.ts";

type Guard<T> = Proof<T, "no_secret_leakage">;

export function handler(req: Request): Guard<Response> {
  if (apiToken() === undefined) {
    return Response.json({ error: "service_unavailable" }, { status: 503 });
  }
  return Response.json({ name: displayName() });
}
