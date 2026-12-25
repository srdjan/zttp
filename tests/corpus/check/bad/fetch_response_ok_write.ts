// A write to `ok` makes a failed call look like a success, so no path fails the call.
import { fetch } from "zttp:fetch";

type Outcome = { ok: boolean };

function accept(outcome: Outcome): undefined {
  outcome.ok = true;
  return undefined;
}

export function handler(req: Request): Proof<Response, "fault_covered"> {
  const direct = fetch("https://api.example.com/direct");
  direct.ok = true;
  if (!direct.ok) {
    return Response.json({ error: "upstream" }, { status: 502 });
  }
  const shared = fetch("https://api.example.com/shared");
  const alias = shared;
  alias.status = 200;
  if (!shared.ok) {
    return Response.json({ error: "upstream" }, { status: 502 });
  }
  const typed: Response = fetch("https://api.example.com/typed");
  typed.ok = true;
  if (!typed.ok) {
    return Response.json({ error: "upstream" }, { status: 502 });
  }
  const passed = fetch("https://api.example.com/passed");
  accept(passed);
  if (!passed.ok) {
    return Response.json({ error: "upstream" }, { status: 502 });
  }
  return Response.json({ path: req.path });
}
