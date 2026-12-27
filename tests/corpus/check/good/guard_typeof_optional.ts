// Proves: a `typeof` test narrows an optional value: the string on one side, the rest on the other.
function size(x: string | number | undefined): number {
    if (typeof x === "string") {
        return x.length;
    }
    if (x === undefined) {
        return 0;
    }
    return x + 1;
}

function handler(req: Request): Proof<Response, "optional_safe"> {
    const tenant = req.headers.get("x-tenant");
    if (typeof tenant !== "string") {
        return Response.json({ size: size(tenant) });
    }
    return Response.json({ tenant: tenant.trim(), size: size(tenant) });
}
