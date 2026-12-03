// Proves: two generic functions in one source each declare their own type parameter list, and an explicit call names one type argument for each.
function outer<T>(value: T): T {
  return value;
}

function inner<U>(item: U): U {
  return item;
}

function handler(req: Request): Proof<Response, "deterministic"> {
  const count: number = outer<number>(1);
  const label: string = inner<string>("x");
  return Response.text([label, String(count)].join(""));
}
