// Proves: a function that returns an init with headers passes every stage.
function noStore(): { status: number; headers: { etag: string } } {
    return { status: 200, headers: { etag: "v1" } };
}

function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({ ok: true }, noStore());
}
