// Proves: a value that only a disjunction tested is still refused at a use (ZTS308).
import { cacheGet } from "zttp:cache";

function describe(x: string | undefined): string {
    return x ?? "none";
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    const a = cacheGet("items", "a");
    const b = cacheGet("items", "b");
    if (a === undefined && b === undefined) {
        return Response.text("missing");
    }
    return Response.text(describe(a));
}
