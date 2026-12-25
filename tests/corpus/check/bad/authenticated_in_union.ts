// One branch of the return type names the property, and the handler still owes it.
export function handler(req: Request): Proof<Response, "authenticated"> | Response {
  return Response.json({ method: req.method });
}
