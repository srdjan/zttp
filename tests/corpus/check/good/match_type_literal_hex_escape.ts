import { match } from "zttp:core";
// Proves: a match arm "A" covers the type "\x41": \xNN is in the closed escape set (docs/ts-restrictions.md ZTS013 row), so the type literal decodes to "A".
type T = "\x41";

function describe(s: T): string {
    return match (s).with("A", () => "a").exhaustive();
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ out: describe("A") });
}
