import { match } from "zttp:core";
// Proves: a pattern that names one field twice is refused at parse time, as a duplicate object-literal key (ZTS033).
type Cmd = { kind: "a" } | { kind: "b" };

function describe(c: Cmd): string | undefined {
  const out = match (
    c
  ).with({ kind: "a", kind: "b" }, () => "never").exhaustive();
  return out;
}

function handler(req: Request): Proof<Response, "deterministic"> {
  const cmd: Cmd = { kind: "b" };
  return Response.json({ out: describe(cmd) });
}
