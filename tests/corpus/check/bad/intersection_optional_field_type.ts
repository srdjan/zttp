// An intersection holds a field of the wrong type. The target does not need the field, but it reads the type.
type Named = { a: string };
type Target = { a?: number };

function inline(value: { a: string } & { b: number }): Target {
  return value;
}

function named(value: Named & { b: number }): Target {
  return value;
}

export function handler(req: Request): Response {
  const first = inline({ a: "x", b: 1 });
  const second = named({ a: "y", b: 2 });
  return Response.json({ first: first.a === undefined, second: second.a === undefined });
}
