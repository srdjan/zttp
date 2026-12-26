import { cacheGet } from "zttp:cache";

function handler(req: Request): Proof<Response, "retry_safe" | "state_isolated" | "result_safe" | "optional_safe" | "input_validated" | "pii_contained" | "injection_safe" | "canonical" | "cost_bounded"> {
  const hits = cacheGet("counters", "hits");
  if (hits === undefined) {
    return Response.json({ hits: "0" });
  }
  return Response.json({ hits: typeof hits === "string" ? hits : "0" });
}
