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
  const body = requestText(req);
  if (!body.ok) { return Response.json({ error: body.error }, { status: 400 }); }
  if (!body.ok || body.value === undefined) {
    return Response.json({ errors: ["request body is not valid text"] }, { status: 400 });
  }
  if (!body.ok) { return Response.json({ error: body.error }, { status: 400 }); }
  const checked = validateJson("item", body.value);
  if (!checked.ok) {
    return Response.json({ errors: checked.errors }, { status: 400 });
  }
  return Response.json(checked.value);
}
