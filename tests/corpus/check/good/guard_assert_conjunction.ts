// Proves: `assert` of a conjunction narrows both names for the code after it.
import { cacheGet } from "zttp:cache";
import { assert } from "zttp:core";

function handler(req: Request): Proof<Response, "optional_safe"> {
    const a = cacheGet("items", "a");
    const b = cacheGet("items", "b");
    assert(a !== undefined && b !== undefined);
    return Response.json({ n: a.length + b.length });
}
