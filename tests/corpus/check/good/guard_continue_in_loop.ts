// Proves: a check that ends the iteration with continue leaves the name present in the rest of the body.
type Item = { name: string | undefined };

function total(items: Item[]): number {
    let sum = 0;
    for (const item of items) {
        const name = item.name;
        if (name === undefined) { continue; }
        sum = sum + name.length;
    }
    return sum;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    return Response.json({ n: total([{ name: req.path }, { name: undefined }]) });
}
