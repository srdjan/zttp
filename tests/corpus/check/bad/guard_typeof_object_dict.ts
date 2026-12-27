// Proves: a Dict passes `typeof x === "object"`, so the test does not leave only the record.
import { dictEmpty } from "zttp:collections";

function title(x: { title: string } | Dict<string, number>): string {
    if (typeof x === "object") {
        return x.title;
    }
    return "none";
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    return Response.text(title(dictEmpty()));
}
