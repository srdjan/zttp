import { schemaCompile, validateJson } from "zttp:validate";

schemaCompile("item", '{"type":"object","required":["name"],"properties":{"name":{"type":"string"}}}');

export function handler(req: Request): Proof<Response, "canonical" | "result_safe" | "input_validated"> {
  const body = requestText(req);
  if (!body.ok) {
    return Response.json({ errors: body.errors }, { status: 400 });
  }
  const text = body.value;
  if (typeof text !== "string") {
    return Response.json({ errors: ["request body must be JSON text"] }, { status: 400 });
  }
  const checked = validateJson("item", text);
  if (!checked.ok) {
    return Response.json({ errors: checked.errors }, { status: 400 });
  }
  return Response.json(checked.value);
}
