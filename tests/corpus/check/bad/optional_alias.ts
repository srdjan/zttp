// A test for `undefined` keeps the other members of an alias.
type Name = string | null | undefined;
type Size = number | undefined;

function shown(name: Name): string {
  if (name === undefined) {
    return "none";
  }
  return name;
}

function size(value: Size): string {
  return value ?? "";
}

export function handler(req: Request): Response {
  return Response.json({ shown: shown(null), size: size(1) });
}
