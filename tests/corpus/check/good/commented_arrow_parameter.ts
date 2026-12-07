// Proves: a comment inside an arrow parameter can contain an unmatched opening parenthesis.
function handler(req: Request): Response {
  const result = [1].map((value /* ( */) => value);
  return Response.text(String(result[0]));
}
