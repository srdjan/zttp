// Proves: a raw built-in type inside a Proof or Effects capsule of an exported return is refused (ZTS061).
export function label(): Proof<string, "deterministic"> {
    return "a";
}

export function stamp(): Proof<Effects<number, "clock">, "read_only"> {
    return Date.now();
}

export function handler(req: Request): Proof<Response, "read_only"> {
    return Response.text("ok");
}
