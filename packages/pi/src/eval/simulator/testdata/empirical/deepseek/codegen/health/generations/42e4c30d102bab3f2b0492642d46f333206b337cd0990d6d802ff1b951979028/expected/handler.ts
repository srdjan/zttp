export function handler(req: Request): Proof<Response, "state_isolated" | "deterministic"> {
  return Response.json({ ok: true });
}
