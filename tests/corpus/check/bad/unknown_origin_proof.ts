// A declared `no_secret_leakage` capsule does not hold when the response holds a cache read.
// ZTS500 names the line of that response.
import { cacheGet } from "zttp:cache";

function handler(req: Request): Proof<Response, "no_secret_leakage"> {
  const hit = cacheGet("ns", "k");
  return Response.text(hit ?? "none");
}
