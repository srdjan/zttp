import { sql, sqlMany } from "zttp:sql";

type Guard<T> = Proof<T, "state_isolated">;

sql("listUsers", "SELECT id, name FROM users ORDER BY id");

export function handler(req: Request): Guard<Response> {
  return Response.json(sqlMany("listUsers"));
}
