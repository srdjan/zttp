// Proves: a tag, a nested node, and a list of nodes are arguments of `h`, and a function can return a node as `unknown`.
function row(name: string): unknown {
  return h("li", { class: "row" }, name);
}

export function handler(req: Request): Proof<Response, "state_isolated" | "result_safe"> {
  const names = ["a", "b"];
  const page = h("main", {}, h("h1", null, "Items"), h("ul", {}, names.map(row)), names.map((name) => h("p", {}, name)));
  return Response.html(renderToString(page));
}
