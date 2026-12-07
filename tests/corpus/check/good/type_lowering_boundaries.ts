// Proves: the largest admitted function type keeps all parameters, and deep arrays and redundant unions remain valid.
type Invoke = (p0: number, p1: number, p2: number, p3: number, p4: number, p5: number, p6: number, p7: number, p8: number, p9: number, p10: number, p11: number, p12: number, p13: number, p14: number) => string;
type Deep = number[][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][][];
type Repeated = undefined | undefined;

function invoke(f: Invoke): string {
  return f(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14);
}

type Guardrails<T> = Proof<T, "result_safe">;

function handler(req: Request): Guardrails<Response> {
  const deep: Deep = [];
  const repeated: Repeated = undefined;
  return Response.text([invoke((p0: number): string => String(p0)), String(deep.length), String(repeated)].join(""));
}
