import { env } from "zttp:env";

export function handler(
  req: Request,
): Proof<Response, "state_isolated" | "no_secret_leakage"> {
  const apiKey = env("API_KEY") ?? "";
  if (apiKey === "") {
    return Response.json({ error: "service unavailable" }, { status: 503 });
  }

  const serviceName = env("SERVICE_NAME") ?? "unknown";
  return Response.json(
    { ok: true },
    { headers: { "x-service": serviceName } },
  );
}
