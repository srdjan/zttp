// Proves: after the failure guard, the value of `requestText` is a string that a schema check accepts.
import { schemaCompile, validateJson } from "zttp:validate";

schemaCompile("item", "{\"type\":\"object\",\"required\":[\"name\"],\"properties\":{\"name\":{\"type\":\"string\"}}}");

export function handler(req: Request): Proof<Response, "state_isolated" | "result_safe"> {
  const body = requestText(req);
  if (!body.ok) {
    return Response.json({ error: "body" }, { status: 400 });
  }
  const item = validateJson("item", body.value);
  if (!item.ok) {
    return Response.json({ error: "item" }, { status: 400 });
  }
  return Response.json({ length: body.value.length });
}
