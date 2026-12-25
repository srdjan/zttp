import { fetch } from "zttp:fetch";
import { schemaCompile, validateObject } from "zttp:validate";

schemaCompile("weatherQuery", '{"type":"object","required":["latitude","longitude"],"properties":{"latitude":{"type":"string","minLength":1,"maxLength":32},"longitude":{"type":"string","minLength":1,"maxLength":32}}}');

export function handler(req: Request): Proof<Response,
  | "state_isolated"
  | "fault_covered"
  | "result_safe"
  | "optional_safe"
  | "no_secret_leakage"
  | "no_credential_leakage"
  | "input_validated"
  | "canonical"
  | "cost_bounded"
> {
  const checked = validateObject("weatherQuery", {
    latitude: req.query.latitude,
    longitude: req.query.longitude
  });
  if (!checked.ok) {
    return Response.json({ error: "missing or invalid latitude or longitude query parameter" }, { status: 400 });
  }
  const upstream = fetch("https://api.open-meteo.com/v1/forecast", {
    query: {
      latitude: checked.value.latitude,
      longitude: checked.value.longitude,
      current_weather: "true"
    },
    maxResponseBytes: 65536
  });
  if (!upstream.ok) {
    return Response.json({ error: "weather service unavailable" }, { status: 502 });
  }
  return Response.json(upstream.json());
}
