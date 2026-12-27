// Proves: an early return on `a === undefined || b === undefined` narrows both names after the `if`.
import { cacheGet } from "zttp:cache";

function measure(x: string): number {
    return x.length;
}

function describe(x: string | undefined): string {
    return x ?? "none";
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    const a = cacheGet("items", "a");
    const b = cacheGet("items", "b");
    if (a === undefined || b === undefined) {
        return Response.text("missing");
    }
    const first = req.headers.get("x-first");
    const second = req.headers.get("x-second");
    if (first === undefined || second === undefined) {
        return Response.text(describe(a));
    }
    return Response.json({ cached: measure(a) + b.length, sent: measure(first) + second.length });
}
