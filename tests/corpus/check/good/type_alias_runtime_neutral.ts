// Proves: a checked structural alias is accepted, and its emitted bytecode stays pinned.
type Guardrails<T> = Proof<T, "result_safe">;
type Count = number;

function handler(req: Request): Guardrails<Response> {
    const count: Count = 1;
    return Response.text(String(count));
}
