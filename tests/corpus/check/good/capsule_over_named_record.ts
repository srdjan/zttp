// Proves: a capsule over a named record is a value of that record when a helper or a parameter supplies it.
type Status = { code: number };

function current(): Proof<Status, "pure"> {
    return { code: 200 };
}

function relay(): Proof<Status, "pure"> {
    return current();
}

function plain(status: Proof<Status, "pure">): Status {
    return status;
}

export function handler(req: Request): Response {
    const status = plain(relay());
    return Response.json({ code: status.code });
}
