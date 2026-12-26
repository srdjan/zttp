// Proves: a generic alias inside a function, record, array, or tuple type is the type that it names.
type Text = { text: string };
type Box<T> = { v: T };
type Tree<T> = { v: T; children: Tree<T>[] };
type Pair = { left: Box<Text>; both: [Box<Text>, number] };

function fromCall(make: () => Box<Text>): Box<Text> {
    return make();
}

function fromField(pair: Pair): Box<Text> {
    return pair.left;
}

function fromTuple(pair: Pair): Box<Text> {
    return pair.both[0];
}

function texts(boxes: Box<Text>[]): string {
    return boxes.map((box) => box.v.text).join(",");
}

function firstChild(tree: Tree<number>): Tree<number> {
    return tree.children[0] ?? tree;
}

export function handler(req: Request): Proof<Response, "deterministic"> {
    const box: Box<Text> = { v: { text: "a" } };
    const pair: Pair = { left: box, both: [box, 1] };
    const leaf: Tree<number> = { v: 2, children: [] };
    const child = firstChild({ v: 1, children: [leaf] });
    return Response.json({
        call: fromCall(() => box).v.text,
        field: fromField(pair).v.text,
        tuple: fromTuple(pair).v.text,
        texts: texts([box, box]),
        child: child.v + 1,
    });
}
