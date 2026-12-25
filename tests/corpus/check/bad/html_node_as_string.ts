// The result of `h` is a node, not text. `renderToString` makes the text.
export function handler(req: Request): Proof<Response, "state_isolated"> {
  const page = h("main", {}, h("h1", {}, "Hello"));
  const text: string = page;
  return Response.html(text);
}
