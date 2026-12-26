// A branch of a conditional expression has the type that its condition leaves.
type Item = { weight: number };

function label(item: Item | undefined): string {
  return item === undefined ? "" : item.weight;
}

function name(item: Item | undefined): string {
  const text = item !== undefined ? item.weight : "";
  return text;
}

export function handler(req: Request): Response {
  return Response.json({ label: label(undefined), name: name({ weight: 1 }) });
}
