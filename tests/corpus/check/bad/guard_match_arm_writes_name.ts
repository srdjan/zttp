// Proves: a match arm that writes the tested name removes the check for the code after the match.
import { match } from "zttp:core";
let current: string | undefined = undefined;

function load(text: string | undefined): number {
    current = text;
    return 1;
}

function reset(kind: "keep" | "clear"): number {
    if (current === undefined) { return 0; }
    const cleared = match(kind)
        .with("keep", () => 0)
        .with("clear", () => {
            current = undefined;
            return 1;
        })
        .exhaustive();
    return current.length + cleared;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    return Response.json({ n: load(req.path) + reset("clear") });
}
