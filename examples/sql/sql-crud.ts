import { schemaCompile, validateJson } from "zttp:validate";
import { sql, sqlExec, sqlMany } from "zttp:sql";

// A stateful (zttp:sql) handler cannot hold the default profile's
// pure/stateless/idempotent/retry_safe, so it declares the narrow set it does
// hold. Without a Spec the compiler must prove the full default profile (ZTS500).
//
// `deterministic` is not on the list either. The GET path returns the rows
// `sqlMany` reads, and a later run of the same request answers with whatever
// the last insert left in the table. This example declared it until the flow
// checker learned that a read from mutable module state varies the same way a
// clock read does - `zttp:sql` declares no clock, so nothing had caught it.
//
// `no_secret_leakage` and `no_credential_leakage` came off the list for the
// same reason one rung deeper. `sqlMany` hands back rows some separate write
// put in the table, and this call holds no reference to that value, so the
// checker cannot follow where a row came from. The binding says so with
// `unknown`, and a value the walk could not trace proves nothing about itself:
// the two properties are cleared where it reaches the response rather than
// held. Nothing here is known to leak - the honest report is that a handler
// returning rows out of a database cannot prove the database holds no secret,
// and it never could.
type CrudGuarantees<T> = Proof<T,
    | "state_isolated"
    | "fault_covered"
    | "result_safe"
    | "optional_safe"
    | "input_validated"
    | "pii_contained"
    | "injection_safe"
    | "canonical"
>;

schemaCompile(
  "todo.create",
  '{"type":"object","required":["title"],"properties":{"title":{"type":"string","minLength":1,"maxLength":120}}}',
);

sql("listTodos", "SELECT id, title, done FROM todos ORDER BY id ASC LIMIT 100");
sql(
  "listTodosAfter",
  "SELECT id, title, done FROM todos WHERE id > :after ORDER BY id ASC LIMIT 100",
);
sql("createTodo", "INSERT INTO todos (title, done) VALUES (:title, 0)");

function handler(req: Request): CrudGuarantees<Response> {
  if (req.method === "GET") {
    const rawAfter: string | number | undefined = req.query.after;
    if (rawAfter === undefined) {
      return Response.json({ items: sqlMany("listTodos") });
    }

    const cursor = String(rawAfter);
    const after = Number(cursor);
    if (
      !Number.isInteger(after) ||
      after < -9007199254740992 ||
      after > 9007199254740992 ||
      String(after) !== cursor
    ) {
      return Response.json(
        { error: "after must be an exact integer from -9007199254740992 to 9007199254740992" },
        { status: 400 },
      );
    }

    return Response.json({ items: sqlMany("listTodosAfter", { after: after }) });
  }

  const parsed = validateJson("todo.create", req.body ?? "");
  if (!parsed.ok) {
    return Response.json({ errors: parsed.errors }, { status: 400 });
  }

  return Response.json(sqlExec("createTodo", { title: parsed.value.title }), {
    status: 201,
  });
}
