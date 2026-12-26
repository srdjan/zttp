import { apiToken, displayName } from "./lib/settings.ts";

type Guard<T> = Proof<T, "state_isolated" | "no_secret_leakage">;

export function handler(req: Request): Guard<Response> {
  const token: string | undefined = apiToken();
  if (token === undefined) {
    return Response.json({ error: "service unavailable" }, { status: 503 });
  }
  const name: string = displayName();
  return Response.json({ name: name });
}
