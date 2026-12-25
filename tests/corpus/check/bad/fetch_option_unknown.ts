// Proves: a fetch option that FetchOptions does not have is refused at each place that gives one (ZTS203).
import { fetch, fetchWithRetry } from "zttp:fetch";
import type { FetchOptions } from "zttp:fetch";

const base = { method: "GET", timeoutMs: 500 };
const declared: FetchOptions = { header: { accept: "application/json" } };

function handler(req: Request): Proof<Response, "state_isolated" | "result_safe"> {
    const literal = fetch("https://api.example.com/a", { qurey: { page: "1" } });
    const named = fetch("https://api.example.com/b", base);
    const retried = fetchWithRetry("https://api.example.com/c", { ...base, body: "x" });
    const typed = fetch("https://api.example.com/d", declared);
    return Response.json({ ok: literal.ok && named.ok && retried.ok && typed.ok });
}
