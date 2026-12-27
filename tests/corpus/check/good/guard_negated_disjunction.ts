// Proves: `!(a === undefined || b === undefined)` proves both names in `if`, in `?:`, and on an early return.
import { cacheGet } from "zttp:cache";

function inBranch(a: string | undefined, b: string | undefined): number {
    if (!(a === undefined || b === undefined)) {
        return a.length + b.length;
    }
    return 0;
}

function inTernary(a: string | undefined, b: string | undefined): number {
    return !(a === undefined || b === undefined) ? a.length + b.length : 0;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    const first = req.headers.get("x-first");
    const second = req.headers.get("x-second");
    const sent = inBranch(first, second) + inTernary(first, second);
    const a = cacheGet("items", "a");
    const b = cacheGet("items", "b");
    if (!(a !== undefined && b !== undefined)) {
        return Response.json({ n: sent });
    }
    return Response.json({ n: a.length + b.length });
}
