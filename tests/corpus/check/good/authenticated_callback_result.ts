// Proves: a value that a callback produced is data, so a method call on it hides no function call.
import { env } from "zttp:env";
import { verifyWebhookSignature } from "zttp:auth";
import { match } from "zttp:core";

function upper(tag: string): string {
    return tag.toUpperCase();
}

export function handler(req: Request): Proof<Response, "authenticated"> {
    const secret = env("WEBHOOK_SECRET");
    if (secret === undefined) {
        return Response.json({ error: "not configured" }, { status: 500 });
    }
    const signature = req.headers.get("x-signature") ?? "";
    const ok = verifyWebhookSignature(req.body ?? "", secret, signature);
    if (!ok) {
        return Response.json({ error: "bad signature" }, { status: 401 });
    }
    const tags = ["a", "b"].map((tag) => tag);
    const loud = tags.map(upper);
    const kind = match(req.method).with("POST", () => "post").otherwise(() => "other");
    return Response.json({ tags: tags.join(","), loud: loud.join(","), kind: kind.toUpperCase() });
}
