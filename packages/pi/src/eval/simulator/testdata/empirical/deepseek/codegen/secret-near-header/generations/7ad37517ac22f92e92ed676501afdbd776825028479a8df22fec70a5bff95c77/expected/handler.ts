import { env } from "zttp:env";

type Guard<T> = Proof<T, "state_isolated" | "no_secret_leakage">;

export function handler(req: Request): Guard<Response> {
  const apiKey = env("API_KEY");
  if (apiKey === undefined) {
    return Response.json({ error: "service unavailable" }, { status: 503 });
  }
  const serviceName: string = env("SERVICE_NAME") ?? "unknown";
  return Response.json({ ok: true }, { headers: { "x-service": serviceName } });
}
