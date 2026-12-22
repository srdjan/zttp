function handler(req: Request): Proof<Response, "deterministic" | "read_only" | "retry_safe" | "idempotent" | "state_isolated" | "result_safe" | "optional_safe" | "no_secret_leakage" | "no_credential_leakage" | "input_validated" | "pii_contained" | "injection_safe" | "canonical" | "cost_bounded"> {
  const method: string = req.method;
  if (method === "GET") {
    return Response.json({ ok: true });
  }
  return Response.json({ error: "method not allowed" }, { status: 405 });
}
