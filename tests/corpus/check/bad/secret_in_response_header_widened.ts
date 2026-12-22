// Proves: a secret in a header member that a narrower parameter type hides still reaches the flow check (ZTS400).
import { env } from "zttp:env";

function send(h: { a: string }): Response {
    return Response.json({ ok: true }, { headers: h });
}

function handler(req: Request): Proof<Response, "deterministic"> {
    const token = env("API_TOKEN") ?? "";
    const wide: { a: string; b: string } = { a: "1", b: token };
    return send(wide);
}
