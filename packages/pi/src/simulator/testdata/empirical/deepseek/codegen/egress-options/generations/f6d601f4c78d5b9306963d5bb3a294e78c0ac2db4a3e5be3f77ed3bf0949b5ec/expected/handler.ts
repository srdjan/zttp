import { fetch } from "zttp:fetch";

type UpstreamGuard<T> = Proof<T,
  | "state_isolated"
  | "fault_covered"
  | "canonical"
  | "cost_bounded"
>;

export function handler(req: Request): UpstreamGuard<Response> {
  const upstream = fetch("https://api.example.com/v1/status", {
    method: "GET",
    headers: { accept: "application/json" },
    maxResponseBytes: 65536
  });
  if (!upstream.ok) {
    return Response.json({ error: "upstream status check failed" }, { status: 502 });
  }
  return Response.json(upstream.json());
}
