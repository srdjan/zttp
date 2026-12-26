// A value of one type parameter does not fit another one, and a concrete value does not fit a parameter.
function swap<T, U>(first: T, second: U): { value: T } {
  return { value: second };
}

function fixed<T>(value: T): { value: T } {
  return { value: "a" };
}

function read<T>(box: { value: T }): string {
  return box.value;
}

export function handler(req: Request): Response {
  return Response.json({ swap: swap(1, "b").value, fixed: fixed(1).value, read: read({ value: 1 }) });
}
