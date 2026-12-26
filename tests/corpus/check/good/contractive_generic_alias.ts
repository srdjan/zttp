// Proves: a cycle through a generic alias that puts its argument in a record is accepted, and the
// type parameter `Leaf` hides the alias of its name.
type Tree = Node<Tree> | string;
type Node<X> = Pair<X>;
type Pair<X> = { left: X; right: X };
type Leaf = Marked<string> | number;
type Marked<Leaf> = Leaf | boolean;

export function handler(req: Request): Proof<Response, "deterministic"> {
    return Response.text("ok");
}
