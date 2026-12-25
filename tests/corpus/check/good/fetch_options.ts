// Proves: every FetchOptions member is accepted in a literal, a named record, a spread, and a declared binding.
import { fetch, fetchWithRetry } from "zttp:fetch";
import type { FetchOptions } from "zttp:fetch";

const base = { method: "POST", headers: { accept: "application/json" } };
const declared: FetchOptions = { query: { page: "1" }, maxResponseBytes: 65536 };

function handler(req: Request): Proof<Response, "state_isolated" | "result_safe"> {
    const literal = fetch("https://api.example.com/a", { method: "POST", headers: { accept: "text/plain" }, body: "x", query: { page: "1" }, maxResponseBytes: 1024 });
    const named = fetch("https://api.example.com/b", base);
    const retried = fetchWithRetry("https://api.example.com/c", { ...base, body: "x" }, { maxRetries: 1 });
    const typed = fetch("https://api.example.com/d", declared);
    const bare = fetch("https://api.example.com/e", {});
    return Response.json({ ok: literal.ok && named.ok && retried.ok && typed.ok && bare.ok });
}
