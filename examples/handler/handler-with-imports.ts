// Example handler using file imports
import { nominal } from "zttp:core";
import { greet, formatJson } from "./utils.ts";
import type { GreetingName } from "./utils.ts";

export function handler(req: Request): Proof<Response, "state_isolated" | "no_secret_leakage" | "injection_safe"> {
  const name: GreetingName = nominal<GreetingName>("world");
  const greeting = greet(name);
  const body = formatJson({ greeting: greeting, status: "ok" });
  return Response.json({ message: greeting });
}
