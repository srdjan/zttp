// Proves: a branch that assigns a string to an optional name leaves it present after the if.
function label(input: string | undefined): number {
    let text: string | undefined = input;
    if (text === undefined) { text = "none"; }
    return text.length;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    return Response.json({ n: label(req.path) });
}
