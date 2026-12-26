// A generic alias inside another type keeps the type of its argument.
type Box<T> = { v: T };
type Pair = { left: Box<number> };

function fromCall(make: () => Box<number>): string {
  return make().v;
}

function fromField(pair: Pair): string {
  return pair.left.v;
}

function fromElement(boxes: Box<number>[]): string {
  const first = boxes[0];
  if (first === undefined) {
    return "";
  }
  return first.v;
}

export function handler(req: Request): Response {
  const text = fromField({ left: { v: 1 } });
  return Response.json({ text: text, more: fromElement([{ v: 1 }]) });
}
