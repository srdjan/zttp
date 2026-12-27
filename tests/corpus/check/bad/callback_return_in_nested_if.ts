// Proves: a callback has the type of a return at any nesting, so a number in it is refused where the array holds strings (ZTS200).

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const sizes = [1, 2, 3];
  const labels: string[] = sizes.map((size: number) => {
    if (size > 1) {
      if (size > 2) {
        if (size > 3) {
          if (size > 4) {
            return 7;
          }
        }
      }
    }
    return "none";
  });
  return Response.json({ first: labels.length });
}
