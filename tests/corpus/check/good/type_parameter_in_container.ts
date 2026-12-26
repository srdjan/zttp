// Proves: a value of a type parameter fits the same parameter inside a record, an array, or a union.
type Box<T> = { value: T };

function wrap<T>(value: T): { value: T } {
    return { value: value };
}

function box<T>(value: T): Box<T> {
    return { value: value };
}

function list<T>(value: T): T[] {
    return [value];
}

function open<T>(held: { value: T }): T {
    return held.value;
}

function present<T>(value: T, given: boolean): T | undefined {
    return given ? value : undefined;
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.json({
        wrap: wrap("a").value,
        box: box(1).value,
        list: list("b"),
        open: open({ value: "c" }),
        present: present("d", true) ?? "none",
    });
}
