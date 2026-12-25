// The second argument of `h` holds the attributes. Text is a child, so it is the third.
export function handler(req: Request): Proof<Response, "state_isolated"> {
  return Response.html(renderToString(h("p", "Hello")));
}
