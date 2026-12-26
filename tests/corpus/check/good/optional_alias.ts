// Proves: an alias of an optional type is an optional type for `??` and for a test against `undefined`.
type Name = string | undefined;
type Mode = "on" | "off" | undefined;
type Person = { name: Name; mode: Mode };

function shown(person: Person): string {
    return person.name ?? "none";
}

function mode(person: Person): string {
    const value = person.mode;
    if (value === undefined) {
        return "off";
    }
    return value;
}

function either(name: Name | number): string {
    const value = name ?? "";
    return typeof value === "string" ? value : "number";
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    const person: Person = { name: "a", mode: undefined };
    return Response.json({ shown: shown(person), mode: mode(person), either: either(1) });
}
