import { schemaCompile, validateJson } from "zttp:validate";

schemaCompile("item", '{"type":"object","required":["name"],"properties":{"name":{"type":"string"}}}');

export function handler(req: Request): Proof<Response,
  | "state_isolated"
  | "fault_covered"
  | "result_safe"
  | "optional_safe"
  | "input_validated"
  | "canonical"
> {
  const raw = requestText(req);
  if (!raw.ok) {
    return Response.json({ errors: [raw.error] }, { status: 400 });
  }
  const text = raw.value;
  if (typeof text !== "string") {
    return Response.json({ errors: ["request body is not readable text"] }, { status: 400 });
  }
  const checked = validateJson("item", text);
  if (!checked.ok) {
    return Response.json({ errors: [checked.error] }, { status: 400 });
  }
  return Response.json(checked.value);
}
