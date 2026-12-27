import { env } from "zttp:env";

type Guard<T> = Proof<T, "state_isolated">;

export function handler(req: Request): Guard<Response> {
  const apiKey = env("API_KEY");
  if (apiKey === undefined) {
    return Response.json({ error: "service unavailable" }, { status: 503 });
  }
  const serviceName = env("SERVICE_NAME");
  const header: string = serviceName ?? "unknown";
  return Response.json({ ok: true }, { headers: { "x-service": header } });
}
