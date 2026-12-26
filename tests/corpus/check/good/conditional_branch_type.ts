// Proves: a conditional expression reads each branch with the type that its condition leaves.
type Circle = { kind: "circle"; radius: number };
type Label = { kind: "label"; text: string };

function count(value: number | undefined): number {
    return value === undefined ? 0 : value;
}

function either(value: string | number): number {
    return typeof value === "string" ? 0 : value;
}

function text(shape: Circle | Label): string {
    return shape.kind === "circle" ? "circle" : shape.text;
}

function first(names: string[]): string {
    const name = names[0];
    const known = name === undefined ? "none" : name;
    return known;
}

function wrap(name: string | undefined): string[] {
    return name === undefined ? [] : [name];
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({
        count: count(1),
        either: either("a"),
        text: text({ kind: "label", text: "b" }),
        first: first(["c"]),
        wrap: wrap("d"),
    });
}
