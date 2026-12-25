import { sql, sqlMany } from "zttp:sql";

type Guard<T> = Proof<T, "state_isolated">;

sql("usersAll", "select id, name from users");

export function handler(req: Request): Guard<Response> {
  const rows = sqlMany("usersAll");
  return Response.json(rows);
}
