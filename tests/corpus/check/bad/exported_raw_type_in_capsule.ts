// Proves: a raw built-in type inside a Proof or Effects capsule of an exported return is refused (ZTS061),
// also when an alias names the capsule.
export function label(): Proof<string, "deterministic"> {
    return "a";
}

export function stamp(): Proof<Effects<number, "clock">, "read_only"> {
    return Date.now();
}

type Total<T> = Proof<T, "total">;
type TotalText = Proof<string, "total">;

export function name(): Total<string> {
    return "a";
}

export function title(): TotalText {
    return "a";
}

export function handler(req: Request): Proof<Response, "read_only"> {
    return Response.text("ok");
}
