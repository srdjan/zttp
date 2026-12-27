// Proves: a call in the condition that can write the tested name voids the guard.
import { assert } from "zttp:core";
let current: string | undefined = "a";

function clear(): boolean {
    current = undefined;
    return true;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    if (current !== undefined && clear()) {
        return Response.json({ n: current.length });
    }
    assert(current !== undefined && clear());
    return Response.json({ n: current.length });
}
