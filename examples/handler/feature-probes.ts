// Focused runtime feature probes for the documented JS subset.

function spreadProbe(): Response {
  const base = { a: 1, b: 2 };
  const obj = { ...base, c: 3 };
  const arr = [0, ...[1, 2], 3];
  const empty = [...[]];
  const emptyThenValue = [...[], 1];
  const valueThenEmpty = [0, ...[]];
  return Response.json({ obj: obj, arr: arr, empty: empty, emptyThenValue: emptyThenValue, valueThenEmpty: valueThenEmpty });
}

function rangeProbe(): Response {
  let seen = "";
  let total = 0;

  for (const i of range(8)) {
    if (i === 1) {
      continue;
    }
    if (i === 5) {
      break;
    }
    seen = [seen, String(i)].join("");
    total = total + i;
  }

  return Response.json({ seen: seen, total: total });
}

type UserEntry = { profile: { name: string } | undefined };
type Users = { active: UserEntry; empty: UserEntry; absent: UserEntry | undefined };

function optionalProbe(): Response {
  const users: Users = {
    active: { profile: { name: "Ada" } },
    empty: { profile: undefined },
    absent: undefined,
  };

  const active = users.active?.profile?.name ?? "missing";
  const empty = users.empty?.profile?.name ?? "missing";
  const absent = users.absent?.profile?.name ?? "missing";

  return Response.json({ active: active, empty: empty, absent: absent });
}

function assertProbe(req: Request): Response {
  if (req.headers.authorization === undefined) {
    return Response.json({ error: "authorization required" }, { status: 400 });
  }
  return Response.json({ authorization: req.headers.authorization });
}

function addBase(base: number, value: number): number {
  return value + base;
}

function closureProbe(): Response {
  return Response.json({ value: addBase(7, 5) });
}

function factorialTail(n: number, acc: number): number {
  if (n === 0) {
    return acc;
  }
  return factorialTail(n - 1, acc * n);
}

function tailProbe(): Response {
  return Response.json({ value: factorialTail(5, 1) });
}

function helpersProbe(): Response {
  const obj = { a: 1, b: 2 };
  const values = Object.values(obj);
  const entries = Object.entries(obj);

  const nums = [-1.8, -1.2, 3.6];
  const floors = nums.map((n) => Math.floor(n));
  const rounded = nums.map((n) => Math.round(n));
  const abs = Math.abs(nums[0] ?? 0);
  const min = Math.min(4, 9);
  const max = Math.max(4, 9);

  const total = [1, 2, 3].reduce((acc, n) => acc + n, 0);

  return Response.json({
    values: values,
    entries: entries,
    floors: floors,
    rounded: rounded,
    abs: abs,
    min: min,
    max: max,
    reduceTotal: total,
  });
}

function forOfClosureProbe(): Response {
  // Each iteration's closure must capture its own binding (per-iteration), so
  // the recorded values are [0, 1, 2], not [2, 2, 2].
  const fns = [];
  for (const i of [0, 1, 2]) {
    fns.push(() => i);
  }
  return Response.json({ captured: [fns[0](), fns[1](), fns[2]()] });
}

function handler(req: Request): Proof<Response, "result_safe" | "optional_safe" | "canonical"> {
  if (req.url === "/spread") {
    return spreadProbe();
  }
  if (req.url === "/range") {
    return rangeProbe();
  }
  if (req.url === "/optional") {
    return optionalProbe();
  }
  if (req.url === "/assert") {
    return assertProbe(req);
  }
  if (req.url === "/closure") {
    return closureProbe();
  }
  if (req.url === "/tail") {
    return tailProbe();
  }
  if (req.url === "/helpers") {
    return helpersProbe();
  }
  if (req.url === "/for-of-closure") {
    return forOfClosureProbe();
  }

  return Response.json({ error: "not found" }, { status: 404 });
}
