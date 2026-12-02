// Proves: a module-level type predicate narrows its argument to the named type in the guarded branch.
function isText(value: unknown): value is string {
  return typeof value === "string";
}

function describe(input: unknown): string {
  if (isText(input)) {
    const text: string = input;
    return text;
  }
  return "other";
}

function handler(req: Request): Proof<Response, "deterministic"> {
  return Response.text(describe("x"));
}
