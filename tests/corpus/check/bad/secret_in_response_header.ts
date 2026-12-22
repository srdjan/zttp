// Proves: an environment value labelled secret that reaches a response header is refused (ZTS400).
import { env } from "zttp:env";

function handler(req: Request): Proof<Response, "deterministic"> {
    const token = env("API_TOKEN") ?? "";
    return Response.json({ ok: true }, { headers: { "x-token": token } });
}
