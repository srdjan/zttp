//! Probe inputs for the restriction gate (`zig build test-ts-restrictions`).
//!
//! This table holds inputs only. A key is the exact text of a form cell in
//! `docs/ts-restrictions.md`, with `\|` written as `|`. The expected codes come
//! from that file, never from this one: the gate reads the code cell of the
//! row that the key names.
//!
//! A refusal row needs one `Refusal` for each backticked span of its form cell
//! (a row with no span needs one with an empty span) and one clean source for
//! its "Write instead" form. A span can have more than one probe, so that the
//! probes together reach each code of the row.

pub const File = struct { name: []const u8, text: []const u8 };

pub const Source = struct {
    text: []const u8,
    /// The path that the check sees. The extension decides ZTS052.
    path: []const u8 = "probe.ts",
    /// Files that a relative import reads, by file name.
    files: []const File = &.{},
};

pub const Refusal = struct {
    /// The backticked span of the form cell that this probe refuses, or "".
    span: []const u8 = "",
    source: Source,
};

pub const RefusalRow = struct {
    key: []const u8,
    refused: []const Refusal,
    clean: Source,
};

// ---------------------------------------------------------------------------
// Source builders
// ---------------------------------------------------------------------------

const head = "export function handler(req: Request): Proof<Response, \"no_secret_leakage\"> {\n";
const tail = head ++ "  return Response.text(\"ok\");\n}\n";

/// Top-level declarations, then a valid handler.
fn top(comptime s: []const u8) []const u8 {
    return s ++ "\n" ++ tail;
}

/// Statements inside a valid handler.
fn body(comptime s: []const u8) []const u8 {
    return head ++ s ++ "\n  return Response.text(\"ok\");\n}\n";
}

fn r(comptime span: []const u8, comptime text: []const u8) Refusal {
    return .{ .span = span, .source = .{ .text = text } };
}

fn rp(comptime span: []const u8, comptime path: []const u8, comptime text: []const u8) Refusal {
    return .{ .span = span, .source = .{ .text = text, .path = path } };
}

fn rf(comptime span: []const u8, comptime text: []const u8, comptime files: []const File) Refusal {
    return .{ .span = span, .source = .{ .text = text, .files = files } };
}

fn c(comptime text: []const u8) Source {
    return .{ .text = text };
}

fn cf(comptime text: []const u8, comptime files: []const File) Source {
    return .{ .text = text, .files = files };
}

const mod_file: []const File = &.{.{ .name = "mod.ts", .text = "export function x(): number {\n  return 1;\n}\n" }};

const fetch_import = "import { fetch, fetchWithRetry } from \"zttp:fetch\";\n";

const g_fn = "function g(): number {\n  return 1;\n}\n";

/// A function whose one parameter has the type text `t`.
fn paramText(comptime t: []const u8) []const u8 {
    return top("function g(a: " ++ t ++ "): number {\n  return 1;\n}");
}

fn param(comptime t: []const u8) Source {
    return c(paramText(t));
}

/// A function that returns the array expression `e` over a `number[]` named `xs`.
fn arr_call(comptime span: []const u8, comptime e: []const u8) Refusal {
    return r(span, top("function g(xs: number[]): unknown {\n  return " ++ e ++ ";\n}"));
}

const box_alias = "type Box<T extends string> = { value: T };\n";
const plain_box_alias = "type Box<T> = { value: T };\n";

const dict_round_trip = "import { dictEmpty, dictSet, dictEntries, dictFromEntries } from \"zttp:collections\";\nfunction g(): boolean {\n  const d = dictSet(dictEmpty(), \"a\", 1);\n  const pairs = dictEntries(d).map((p) => [p[0], p[1] * 2]);\n  const rebuilt = dictFromEntries(pairs);\n  return rebuilt.ok;\n}\n" ++ tail;

const dict_reduce = "import { dictEmpty, dictSet, dictEntries } from \"zttp:collections\";\nfunction g(): number {\n  const d = dictSet(dictEmpty(), \"a\", 1);\n  return dictEntries(d).reduce((acc, p) => acc + p[1], 0);\n}\n" ++ tail;

const dict_bulk = "import { dictEmpty, dictSet, dictMapValues, dictFilter, dictFold } from \"zttp:collections\";\nfunction g(): number {\n  const d = dictSet(dictEmpty(), \"a\", 1);\n  const m = dictMapValues(d, (v, k) => v * 2);\n  const f = dictFilter(m, (v, k) => v > 0);\n  return dictFold(f, (acc, v, k) => acc + v, 0);\n}\n" ++ tail;

const match_import = "import { match } from \"zttp:core\";\n";
const assert_import = "import { assert } from \"zttp:core\";\n";
const nominal_alias = "import type { Nominal } from \"zttp:core\";\ndeclare const idBrand: unique symbol;\ntype Id = Nominal<string, typeof idBrand>;\n";
const command_type = match_import ++ "type Cmd = { kind: \"a\"; text: string } | { kind: \"b\"; text: string };\n";
const complete_command = command_type ++ "function g(c: Cmd): string {\n  return match(c).with({ kind: \"a\" }, (a) => a.text).with({ kind: \"b\" }, (b) => b.text).exhaustive();\n}";

// ---------------------------------------------------------------------------
// Refusal rows
// ---------------------------------------------------------------------------

const refusal_rows_a = [_]RefusalRow{
    // ----- Source Files And Modules -----
    .{
        .key = "A `.js`, `.jsx`, `.tsx`, or unknown file extension",
        .refused = &.{
            rp(".js", "probe.js", tail),
            rp(".jsx", "probe.jsx", tail),
            rp(".tsx", "probe.tsx", tail),
            rp(".js", "probe.foo", tail),
        },
        .clean = c(tail),
    },
    .{
        .key = "`import X from \"mod\"` (default import)",
        .refused = &.{rf("import X from \"mod\"", top("import X from \"./mod.ts\";"), mod_file)},
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`import * as X from \"mod\"` (namespace import)",
        .refused = &.{rf("import * as X from \"mod\"", top("import * as X from \"./mod.ts\";"), mod_file)},
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`import \"mod\"` (side-effect import)",
        .refused = &.{rf("import \"mod\"", top("import \"./mod.ts\";"), mod_file)},
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`import(\"mod\")` (dynamic import)",
        .refused = &.{rf("import(\"mod\")", body("  const m = import(\"./mod.ts\");"), mod_file)},
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`export { x } from \"mod\"` and `export { x }`, also of a local name",
        .refused = &.{
            rf("export { x } from \"mod\"", top("export { x } from \"./mod.ts\";"), mod_file),
            rf("export { x }", top("import { x } from \"./mod.ts\";\nexport { x };"), mod_file),
            r("export { x }", top("const x: number = 1;\nexport { x };")),
        },
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction n(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`export * from \"mod\"`",
        .refused = &.{rf("export * from \"mod\"", top("export * from \"./mod.ts\";"), mod_file)},
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },
    .{
        .key = "`export default ...`",
        .refused = &.{r("export default ...", "export default function handler(req: Request): Response {\n  return Response.text(\"ok\");\n}\n")},
        .clean = c(tail),
    },
    .{
        .key = "`export let x = ...` (mutable top-level export)",
        .refused = &.{r("export let x = ...", top("export let x = 1;"))},
        .clean = c(top("export const x = 1;")),
    },
    .{
        .key = "A top-level `let` that is never reassigned",
        .refused = &.{r("let", top("let x = 1;"))},
        .clean = c(top("const x = 1;")),
    },
    .{
        .key = "A handler that writes to a module-scope variable",
        .refused = &.{r("", "let counter = 0;\n" ++ head ++ "  counter = counter + 1;\n  return Response.text(\"ok\");\n}\n")},
        .clean = c(body("  let counter = 0;\n  counter = counter + 1;")),
    },
    .{
        .key = "An unknown `zttp:` module, or a name that the module does not export",
        .refused = &.{
            r("zttp:", top("import { x } from \"zttp:nope\";")),
            r("zttp:", top("import { nope } from \"zttp:collections\";")),
        },
        .clean = c(top("import { dictEmpty } from \"zttp:collections\";\nconst d: Dict<string, number> = dictEmpty();")),
    },
    .{
        .key = "An `import type` of a name that a built-in module does not export",
        .refused = &.{
            r("import type", top("import type { Nope } from \"zttp:fetch\";")),
            r("import type", top("import type { FetchOptions, Nope } from \"zttp:fetch\";")),
            r("import type", top("import type { Nope } from \"zttp:collections\";")),
            r("import type", top("import type { Nope } from \"zttp:result\";")),
            r("import type", top("import type { FetchError, Nope } from \"zttp:fetch\";")),
        },
        .clean = c(top("import type { Nominal } from \"zttp:core\";\nimport type { Result } from \"zttp:result\";\nimport type { FetchError, FetchOptions } from \"zttp:fetch\";\nfunction g(o: FetchOptions, e: FetchError, r: Result<number, FetchError>): Result<number, FetchError> {\n  return r;\n}")),
    },
    .{
        .key = "`namespace` and `module` declarations",
        .refused = &.{
            r("namespace", top("namespace N {\n  export const a = 1;\n}")),
            r("module", top("module M {\n  export const a = 1;\n}")),
        },
        .clean = cf(top("import { x } from \"./mod.ts\";\nfunction y(): number {\n  return x();\n}"), mod_file),
    },

    // ----- Lexical Rules -----
    .{
        .key = "An escape outside the closed set, such as `\"a\\qb\"`",
        .refused = &.{r("\"a\\qb\"", body("  const s = \"a\\qb\";"))},
        .clean = c(body("  const s = \"a\\nb\";")),
    },
    .{
        .key = "A backslash before a real newline",
        .refused = &.{r("", body("  const s = \"a\\\nb\";"))},
        .clean = c(body("  const s = \"ab\";")),
    },
    .{
        .key = "A string literal that reaches the end of its line",
        .refused = &.{r("", body("  const s = \"abc\n;"))},
        .clean = c(body("  const s = \"abc\";")),
    },
    .{
        .key = "`0x` with no digits, and `1e` with no exponent digits",
        .refused = &.{
            r("0x", body("  const n = 0x;")),
            r("1e", body("  const n = 1e;")),
        },
        .clean = c(body("  const n = 0x1f;")),
    },
    .{
        .key = "A binary or octal literal, such as `0b101` and `0o17`",
        .refused = &.{
            r("0b101", body("  const n = 0b101;")),
            r("0o17", body("  const n = 0o17;")),
        },
        .clean = c(body("  const n = 0x1f;")),
    },
    .{
        .key = "A number with no digit before the point, such as `.5`",
        .refused = &.{r(".5", body("  const n = .5;"))},
        .clean = c(body("  const n = 0.5;")),
    },
    .{
        .key = "A legacy octal literal such as `0755`",
        .refused = &.{r("0755", body("  const n = 0755;"))},
        .clean = c(body("  const n = 493;")),
    },
    .{
        .key = "A numeric separator such as `1_000`",
        .refused = &.{r("1_000", body("  const n = 1_000;"))},
        .clean = c(body("  const n = 1000;")),
    },
    .{
        .key = "A character above ASCII in an identifier",
        .refused = &.{r("", body("  const caf\u{e9} = 1;"))},
        .clean = c(body("  const cafe = 1;")),
    },
    .{
        .key = "A statement with no `;`",
        .refused = &.{r(";", body("  const x = 1"))},
        .clean = c(body("  const x = 1;")),
    },

    // ----- Declarations And Bindings -----
    .{
        .key = "`var`",
        .refused = &.{r("var", body("  var x = 1;"))},
        .clean = c(body("  const x = 1;")),
    },
    .{
        .key = "A `let` that is never reassigned",
        .refused = &.{r("let", body("  let x = 1;"))},
        .clean = c(body("  const x = 1;")),
    },
    .{
        .key = "Object or array declaration destructuring, and destructuring renames",
        .refused = &.{
            r("", body("  const o = { a: 1 };\n  const { a } = o;")),
            r("", body("  const xs = [1, 2];\n  const [a, b] = xs;")),
            r("", body("  const o = { a: 1 };\n  const { a: b } = o;")),
        },
        .clean = c(body("  const o = { a: 1 };\n  const a = o.a;")),
    },
    .{
        .key = "`class` declarations and `class` expressions",
        .refused = &.{
            r("class", top("class A {\n}")),
            r("class", body("  const A = class {\n  };")),
        },
        .clean = c(top("type A = { a: number };")),
    },
    .{
        .key = "`declare` declarations other than the exact top-level unique-symbol brand declaration",
        .refused = &.{r("declare", top("declare const a: number;"))},
        .clean = c(top("import type { Nominal } from \"zttp:core\";\ndeclare const idBrand: unique symbol;\ntype Id = Nominal<string, typeof idBrand>;")),
    },
    .{
        .key = "A runtime read of a unique-symbol brand, such as `idBrand` in a value expression",
        .refused = &.{r("idBrand", top("declare const idBrand: unique symbol;\nfunction g(): unknown {\n  return idBrand;\n}"))},
        .clean = c(top("import type { Nominal } from \"zttp:core\";\ndeclare const idBrand: unique symbol;\ntype Id = Nominal<string, typeof idBrand>;")),
    },
    .{
        .key = "`abstract class`",
        .refused = &.{r("abstract class", top("abstract class A {\n}"))},
        .clean = c(top("type A = { a: number };")),
    },
    .{
        .key = "The non-null assertion `x!`",
        .refused = &.{r("x!", body("  const x: number | undefined = 1;\n  const b = x!;"))},
        .clean = c(body("  const x: number | undefined = 1;\n  const b = x ?? 0;")),
    },
    .{
        .key = "A function overload, which is a signature with no body",
        .refused = &.{r("", top("function f(a: number): number;\nfunction f(a: string): string;\nfunction f(a: unknown): unknown {\n  return a;\n}"))},
        .clean = c(top("function f(a: number | string): number | string {\n  return a;\n}")),
    },
    .{
        .key = "A comma expression, such as `(1, 2)` and `f(), g();`",
        .refused = &.{
            r("(1, 2)", body("  const a = (1, 2);")),
            r("f(), g();", top("function f(): number {\n  return 1;\n}\nfunction g(): number {\n  return 2;\n}\nfunction h(): number {\n  f(), g();\n  return 0;\n}")),
        },
        .clean = c(body("  const a = 2;")),
    },
    .{
        .key = "A tagged template, which is a template literal after an expression",
        .refused = &.{r("", body("  const a = String`x`;"))},
        .clean = c(body("  const a = String(\"x\");")),
    },
    .{
        .key = "`enum` and `const enum`",
        .refused = &.{
            r("enum", top("enum E {\n  A,\n}")),
            r("const enum", top("const enum E {\n  A,\n}")),
        },
        .clean = c(top("type E = \"a\" | \"b\";")),
    },
    .{
        .key = "Decorators (`@decorator`)",
        .refused = &.{r("@decorator", top("@decorator\nfunction f(): number {\n  return 1;\n}"))},
        .clean = c(top("function f(): number {\n  return 1;\n}")),
    },
    .{
        .key = "`implements` and access modifiers (`public`, `private`, `protected`)",
        .refused = &.{
            r("implements", top("class A implements B {\n}")),
            r("public", top("class A {\n  public a: number;\n}")),
            r("private", top("class A {\n  private a: number;\n}")),
            r("protected", top("class A {\n  protected a: number;\n}")),
        },
        .clean = c(top("type A = { a: number };")),
    },
    .{
        .key = "`interface X { ... }`",
        .refused = &.{r("interface X { ... }", top("interface X {\n  a: number;\n}"))},
        .clean = c(top("type X = { a: number };")),
    },
    .{
        .key = "`distinct type X = string;`",
        .refused = &.{r("distinct type X = string;", top("distinct type X = string;"))},
        .clean = c(top(nominal_alias)),
    },
    .{
        .key = "A legacy `structural` declaration",
        .refused = &.{r("structural", top("structural X = number;"))},
        .clean = c(top("type X = number;")),
    },
    .{
        .key = "A legacy `nominal` declaration",
        .refused = &.{r("nominal", top("nominal Id = string;"))},
        .clean = c(top(nominal_alias)),
    },
    .{
        .key = "A raw initializer assigned to a nominal type, such as `const id: Id = \"a\";`",
        .refused = &.{r("const id: Id = \"a\";", top(nominal_alias ++ "function g(): string {\n  const id: Id = \"a\";\n  return id;\n}"))},
        .clean = c(top("import { nominal } from \"zttp:core\";\n" ++ nominal_alias ++ "function g(): string {\n  const id: Id = nominal<Id>(\"a\");\n  return id;\n}")),
    },
    .{
        .key = "A `nominal` type over a record, tuple, union, or function",
        .refused = &.{
            r("nominal", top("nominal X = { a: number };")),
            r("nominal", top("nominal X = [number, number];")),
            r("nominal", top("nominal X = string | number;")),
            r("nominal", top("nominal X = (a: number) => number;")),
        },
        .clean = c(top(nominal_alias)),
    },
    .{
        .key = "An arrow outside a direct call argument: a bound arrow such as `const double = (x) => x * 2;`, an exported one such as `export const f = (x: number): number => x;`, a returned arrow such as `return (x) => x;`, an arrow in a record field such as `{ f: (x) => x }`, an immediately called arrow such as `((x) => x)(1)`, and an arrow as a `?:` arm",
        .refused = &.{
            r("const double = (x) => x * 2;", top("const double = (x: number): number => x * 2;\nfunction use(): number {\n  return double(1) + double(2);\n}")),
            r("export const f = (x: number): number => x;", top("export const f = (x: number): number => x;")),
            r("return (x) => x;", top("function g(): (x: number) => number {\n  return (x: number): number => x;\n}")),
            r("{ f: (x) => x }", top("function g(): number {\n  const o = { f: (x: number): number => x };\n  return o.f(1);\n}")),
            r("((x) => x)(1)", top("function g(): number {\n  return ((x: number): number => x)(1);\n}")),
            r("?:", top("function g(c: boolean): number[] {\n  const xs: number[] = [1];\n  return xs.map(c ? (x: number): number => x : (x: number): number => x + 1);\n}")),
        },
        .clean = c(top("function g(): number[] {\n  const xs: number[] = [1];\n  return xs.map((x: number): number => x + 1);\n}")),
    },
    .{
        .key = "A nominal type called as a function, such as `Id(\"a\")`",
        .refused = &.{r("Id(\"a\")", top(nominal_alias ++ "function g(): string {\n  const x = Id(\"a\");\n  return x;\n}"))},
        .clean = c(top("import { nominal } from \"zttp:core\";\nimport type { Nominal } from \"zttp:core\";\ndeclare const idBrand: unique symbol;\ntype Id = Nominal<string, typeof idBrand>;\nfunction g(): string {\n  const x: Id = nominal<Id>(\"a\");\n  return x;\n}")),
    },

    // ----- Functions And Parameters -----
    .{
        .key = "Function expressions, named or anonymous",
        .refused = &.{
            r("", body("  const f = function (x: number): number {\n    return x;\n  };")),
            r("", body("  const f = function g(x: number): number {\n    return x;\n  };")),
        },
        .clean = c(top("function f(x: number): number {\n  return x;\n}")),
    },
    .{
        .key = "Generators (`function*`) and `yield`",
        .refused = &.{
            r("function*", top("function* g() {\n  yield 1;\n}")),
            r("yield", top("function* g() {\n  yield 1;\n}")),
        },
        .clean = c(top("function g(): number[] {\n  return [1];\n}")),
    },
    .{
        .key = "`async` functions, `await`, and `Promise`",
        .refused = &.{
            r("async", top("async function f(): Promise<number> {\n  return 1;\n}")),
            r("await", top("async function f(): Promise<number> {\n  return await 1;\n}")),
            r("Promise", body("  const p = Promise.resolve(1);")),
        },
        .clean = c(top("function f(): number {\n  return 1;\n}")),
    },
    .{
        .key = "A default parameter, such as `limit = 50`",
        .refused = &.{r("limit = 50", top("function f(limit: number = 50): number {\n  return limit;\n}"))},
        .clean = c(top("function f(limit: number | undefined): number {\n  const resolved = limit ?? 50;\n  return resolved;\n}")),
    },
    .{
        .key = "Optional parameter shorthand `name?: T`",
        .refused = &.{r("name?: T", top("function f(name?: string): string {\n  return \"a\";\n}"))},
        .clean = c(top("function f(name: string | undefined): string {\n  return name ?? \"a\";\n}")),
    },
    .{
        .key = "Rest parameters `...args`",
        .refused = &.{r("...args", top("function f(...args: number[]): number {\n  return 1;\n}"))},
        .clean = c(top("function f(args: number[]): number {\n  return 1;\n}")),
    },
    .{
        .key = "Type parameters on an arrow, such as `<T>(x: T) => x`",
        .refused = &.{r("<T>(x: T) => x", top("function g(): number[] {\n  return [1].map(<T>(x: T) => x);\n}"))},
        .clean = c(top("function g(): number[] {\n  return [1].map((x: number) => x);\n}")),
    },
    .{
        .key = "An empty type parameter or type argument, such as `<A, ,B>`, `<A,>`, `B<number,>`, and `f<,number>(1)`",
        .refused = &.{
            r("<A, ,B>", top("function f<A, ,B>(a: A): A {\n  return a;\n}")),
            r("<A,>", top("function f<A,>(a: A): A {\n  return a;\n}")),
            r("B<number,>", top("type B<T> = { v: T };\nfunction g(a: B<number,>): number {\n  return 1;\n}")),
            r("f<,number>(1)", top("function f<T>(a: T): T {\n  return a;\n}\nfunction g(): number {\n  return f<,number>(1);\n}")),
        },
        .clean = c(top("function f<A, B>(a: A): A {\n  return a;\n}")),
    },
    .{
        .key = "A duplicate parameter name, such as `function f(a: number, a: number)`, and a duplicate type parameter, such as `function f<T, T>(a: T): T` and `type Box<T, T> = T;`",
        .refused = &.{
            r("function f(a: number, a: number)", top("function g(a: number, a: number): number {\n  return a;\n}")),
            r("function f(a: number, a: number)", body("  const xs: number[] = [1];\n  const ys = xs.map((a, a) => a);")),
            r("function f<T, T>(a: T): T", top("function g<T, T>(a: T): T {\n  return a;\n}")),
            r("type Box<T, T> = T;", top("type Box<T, T> = T;")),
        },
        .clean = c(top("type Box<T, U> = T;\nfunction g<T, U>(a: T, b: U): T {\n  return a;\n}")),
    },
    .{
        .key = "An assignment to a parameter, such as `a = a + 1` for a function parameter and `x = 0` for an arrow parameter",
        .refused = &.{
            r("a = a + 1", top("function g(a: number): number {\n  a = a + 1;\n  return a;\n}")),
            r("x = 0", body("  const xs: number[] = [1, 2];\n  const ys = xs.map((x: number): number => {\n    x = 0;\n    return x;\n  });\n  assert ys.length > 0;")),
        },
        .clean = c(top("function g(a: number): number {\n  const b: number = a + 1;\n  return b;\n}")),
    },
    .{
        .key = "A function declaration inside a function body or a block, such as `function inner(): number`",
        .refused = &.{
            r("function inner(): number", body("  function inner(): number {\n    return 1;\n  }\n  assert inner() > 0;")),
            r("function inner(): number", top("function outer(c: boolean): number {\n  if (c) {\n    function inner(): number {\n      return 1;\n    }\n    return inner();\n  }\n  return 0;\n}")),
        },
        .clean = c(top("function inner(): number {\n  return 1;\n}\nfunction outer(): number {\n  return inner();\n}")),
    },
    .{
        .key = "A callback that writes a binding of an enclosing function, such as `t = x`, `counts[0] = x`, or `out.push(x)` in an arrow whose enclosing function declares the name",
        .refused = &.{
            r("t = x", top("function g(xs: number[]): number {\n  let t = 0;\n  const ys = xs.map((x: number): number => {\n    t = x;\n    return x;\n  });\n  return t + ys.length;\n}")),
            r("counts[0] = x", top("function g(xs: number[]): number {\n  const counts: number[] = [0];\n  const ys = xs.map((x: number): number => {\n    counts[0] = x;\n    return x;\n  });\n  return counts.length + ys.length;\n}")),
            r("out.push(x)", top("function g(xs: number[]): number[] {\n  const out: number[] = [];\n  const ys = xs.map((x: number): number => out.push(x));\n  return out;\n}")),
        },
        .clean = c(top("function g(xs: number[]): number[] {\n  const out: number[] = [];\n  for (const x of xs) {\n    out.push(x);\n  }\n  return out;\n}")),
    },
    .{
        .key = "Call-site spread `f(...args)`",
        .refused = &.{r("f(...args)", top("function f(a: number): number {\n  return a;\n}\nfunction g(args: number[]): number {\n  return f(...args);\n}"))},
        .clean = c(top("function f(a: number): number {\n  return a;\n}\nfunction g(args: number[]): number {\n  return f(1);\n}")),
    },
    .{
        .key = "A named function without parameter or return annotations",
        .refused = &.{r("", top("function f(x) {\n  return x;\n}"))},
        .clean = c(top("function f(x: number): number {\n  return x;\n}")),
    },
    .{
        .key = "A call with too few or too many arguments",
        .refused = &.{
            r("", top("function f(a: number, b: number): number {\n  return a;\n}\nfunction g(): number {\n  return f(1);\n}")),
            r("", top("function f(a: number): number {\n  return a;\n}\nfunction g(): number {\n  return f(1, 2);\n}")),
        },
        .clean = c(top("function f(a: number): number {\n  return a;\n}\nfunction g(): number {\n  return f(1);\n}")),
    },
    .{
        .key = "A returned value of a type that the declared return type does not admit, such as a string for a `number`",
        .refused = &.{r("number", top("function g(): number {\n  return \"x\";\n}"))},
        .clean = c(top("function g(): number {\n  return 1;\n}")),
    },
    .{
        .key = "`this` and `super`",
        .refused = &.{
            r("this", top("function f(): number {\n  return this;\n}")),
            r("super", top("function f(): number {\n  return super.a;\n}")),
        },
        .clean = c(top("function f(ctx: number): number {\n  return ctx;\n}")),
    },
    .{
        .key = "An exported function that reaches a capability with no `Effects<...>` return ceiling",
        .refused = &.{r("Effects<...>", top("import { env } from \"zttp:env\";\ntype Name = { name: string };\ntype B<T> = Proof<T, \"read_only\">;\nexport function f(): B<Name> {\n  return { name: env(\"A\") ?? \"\" };\n}"))},
        .clean = c(top("import { env } from \"zttp:env\";\ntype Name = { name: string };\ntype B<T> = Proof<T, \"read_only\">;\nexport function f(): B<Effects<Name, \"env\" | \"policy_check\">> {\n  return { name: env(\"A\") ?? \"\" };\n}")),
    },
    .{
        .key = "A module-internal function that declares an `Effects<...>` ceiling",
        .refused = &.{r("Effects<...>", top("function f(): Effects<string, \"env\"> {\n  return \"a\";\n}"))},
        .clean = c(top("function f(): string {\n  return \"a\";\n}")),
    },
    .{
        .key = "An `await` outside an async function",
        .refused = &.{r("await", body("  const a = await 1;"))},
        .clean = c(top("function g(): number {\n  return 1;\n}")),
    },
    .{
        .key = "A generic call in which no argument fixes a type parameter",
        .refused = &.{r("", top("function f<T>(): number {\n  return 1;\n}\nfunction g(): number {\n  return f();\n}"))},
        .clean = c(top("function f<T>(): number {\n  return 1;\n}\nfunction g(): number {\n  return f<number>();\n}")),
    },
    .{
        .key = "An exported helper with no `Proof<...>` capsule, when the handler has no `Proof<...>` capsule, or its capsule names `pure`, `read_only`, or `deterministic`",
        .refused = &.{
            r("Proof<...>", nominal_alias ++ "export function helper(a: Id): Id {\n  return a;\n}\nexport function handler(req: Request): Response {\n  return Response.text(\"ok\");\n}\n"),
            r("pure", nominal_alias ++ "export function helper(a: Id): Id {\n  return a;\n}\nexport function handler(req: Request): Proof<Response, \"pure\"> {\n  return Response.text(\"ok\");\n}\n"),
            r("read_only", nominal_alias ++ "export function helper(a: Id): Id {\n  return a;\n}\nexport function handler(req: Request): Proof<Response, \"read_only\"> {\n  return Response.text(\"ok\");\n}\n"),
            r("deterministic", nominal_alias ++ "export function helper(a: Id): Id {\n  return a;\n}\nexport function handler(req: Request): Proof<Response, \"deterministic\"> {\n  return Response.text(\"ok\");\n}\n"),
        },
        .clean = c(nominal_alias ++ "export function helper(a: Id): Proof<Id, \"deterministic\"> {\n  return a;\n}\nexport function handler(req: Request): Proof<Response, \"deterministic\"> {\n  return Response.text(\"ok\");\n}\n"),
    },

    // ----- Statements And Control Flow -----
    .{
        .key = "A legacy `assert predicate;` statement",
        .refused = &.{r("assert predicate;", body("  assert req.method === \"GET\";"))},
        .clean = c(assert_import ++ body("  assert(req.method === \"GET\");")),
    },
    .{
        .key = "`switch` / `case`",
        .refused = &.{
            r("switch", body("  const n = 1;\n  switch (n) {\n    default:\n  }")),
            r("case", body("  const n = 1;\n  switch (n) {\n    case 1:\n  }")),
        },
        .clean = c(top(match_import ++ "function f(n: number): number {\n  return match(n).with(1, () => 1).otherwise(() => 0);\n}")),
    },
    .{
        .key = "`while` and `do...while`",
        .refused = &.{
            r("while", body("  while (false) {\n  }")),
            r("do...while", body("  do {\n  } while (false);")),
        },
        .clean = c(body("  for (const i of range(3)) {\n    const y = i;\n  }")),
    },
    .{
        .key = "`for...in`",
        .refused = &.{r("for...in", body("  const o = { a: 1 };\n  for (const k in o) {\n  }"))},
        .clean = c(body("  const o = { a: 1 };\n  for (const k of Object.keys(o)) {\n    const y = k;\n  }")),
    },
    .{
        .key = "`throw`, `try`, `catch`, and `finally`",
        .refused = &.{
            r("throw", body("  throw 1;")),
            r("try", body("  try {\n  } finally {\n  }")),
            r("catch", body("  try {\n  } catch (e) {\n  }")),
            r("finally", body("  try {\n  } finally {\n  }")),
        },
        .clean = c(body("  return Response.text(\"no\", { status: 400 });")),
    },
    .{
        .key = "`debugger;`",
        .refused = &.{r("debugger;", body("  debugger;"))},
        .clean = c(body("  const x = 1;")),
    },
    .{
        .key = "An empty statement `;`",
        .refused = &.{r(";", body("  ;"))},
        .clean = c(body("  const x = 1;")),
    },
    .{
        .key = "A bare block statement, such as `{ const a = 1; }`",
        .refused = &.{r("{ const a = 1; }", body("  { const a = 1; }"))},
        .clean = c(body("  const a = 1;")),
    },
    .{
        .key = "An empty body of `if`, `else`, or `for...of`, such as `if (c) {}`",
        .refused = &.{
            r("if", body("  const c = req.method === \"GET\";\n  if (c) {}")),
            r("else", body("  const c = req.method === \"GET\";\n  if (c) {\n    return Response.text(\"get\");\n  } else {}")),
            r("for...of", body("  for (const x of [1, 2]) {}")),
            r("if (c) {}", body("  const c = req.method === \"GET\";\n  if (c) {}")),
        },
        .clean = c(body("  const c = req.method === \"GET\";\n  if (c) {\n    return Response.text(\"get\");\n  }")),
    },
    .{
        .key = "A fallback `assert` form",
        .refused = &.{r("assert", body("  assert 1 === 1, Response.text(\"no\");"))},
        .clean = c(body("  if (1 !== 1) {\n    return Response.text(\"no\");\n  }")),
    },
    .{
        .key = "A `for...of` body that mutates the collection that it iterates",
        .refused = &.{r("for...of", body("  const xs = [1, 2];\n  for (const x of xs) {\n    xs.push(x);\n  }"))},
        .clean = c(body("  const xs = [1, 2];\n  const ys = [1, 2];\n  for (const x of xs) {\n    ys.push(x);\n  }")),
    },
    .{
        .key = "`range(n).map(f)` and other array members on `range(n)`",
        .refused = &.{
            r("range(n).map(f)", body("  const ys = range(3).map((i: number): number => i);")),
            r("range(n)", body("  const ys = range(3).filter((i: number): boolean => i > 0);")),
        },
        .clean = c(body("  for (const i of range(3)) {\n    const y = i;\n  }")),
    },

    // ----- Operators And Expressions -----
    .{
        .key = "`==` and `!=`",
        .refused = &.{
            r("==", body("  const a: boolean = 1 == 1;")),
            r("!=", body("  const a: boolean = 1 != 1;")),
        },
        .clean = c(body("  const a: boolean = 1 === 1;\n  const b: boolean = 1 !== 1;")),
    },
    .{
        .key = "`++` and `--`, prefix and postfix",
        .refused = &.{
            r("++", body("  let i = 0;\n  i++;")),
            r("++", body("  let i = 0;\n  ++i;")),
            r("--", body("  let i = 0;\n  i--;")),
            r("--", body("  let i = 0;\n  --i;")),
        },
        .clean = c(body("  let i = 0;\n  i = i + 1;")),
    },
    .{
        .key = "Compound assignment: `+=`, `-=`, `*=`, `/=`, `%=`, `**=`, `&=`, `|=`, `^=`, `<<=`, `>>=`, `>>>=`",
        .refused = &.{
            r("+=", body("  let x = 1;\n  x += 1;")),
            r("-=", body("  let x = 1;\n  x -= 1;")),
            r("*=", body("  let x = 1;\n  x *= 1;")),
            r("/=", body("  let x = 1;\n  x /= 1;")),
            r("%=", body("  let x = 1;\n  x %= 1;")),
            r("**=", body("  let x = 1;\n  x **= 1;")),
            r("&=", body("  let x = 1;\n  x &= 1;")),
            r("|=", body("  let x = 1;\n  x |= 1;")),
            r("^=", body("  let x = 1;\n  x ^= 1;")),
            r("<<=", body("  let x = 1;\n  x <<= 1;")),
            r(">>=", body("  let x = 1;\n  x >>= 1;")),
            r(">>>=", body("  let x = 1;\n  x >>>= 1;")),
        },
        .clean = c(body("  let x = 1;\n  x = x + 1;")),
    },
    .{
        .key = "Logical assignment: `&&=`, `||=`, `??=`",
        .refused = &.{
            r("&&=", body("  let x = true;\n  x &&= false;")),
            r("||=", body("  let x = true;\n  x ||= false;")),
            r("??=", body("  let x: number | undefined = undefined;\n  x ??= 1;")),
        },
        .clean = c(body("  let x = true;\n  x = x && false;")),
    },
    .{
        .key = "Bitwise operators `&`, `|`, `^`, `~`, `<<`, `>>`, and `>>>`",
        .refused = &.{
            r("&", body("  const a = 6 & 3;")),
            r("|", body("  const a = 6 | 3;")),
            r("^", body("  const a = 6 ^ 3;")),
            r("~", body("  const a = ~6;")),
            r("<<", body("  const a = 6 << 1;")),
            r(">>", body("  const a = 6 >> 1;")),
            r(">>>", body("  const a = 6 >>> 1;")),
        },
        .clean = c(body("  const a = 6 % 4;")),
    },
    .{
        .key = "The `**` operator",
        .refused = &.{r("**", body("  const a = 2 ** 3;"))},
        .clean = c(body("  const a = Math.pow(2, 3);")),
    },
    .{
        .key = "`instanceof`",
        .refused = &.{r("instanceof", body("  const a = req instanceof Request;"))},
        .clean = c(top(complete_command)),
    },
    .{
        .key = "The `in` operator",
        .refused = &.{r("in", body("  const o = { a: 1 };\n  const a = \"a\" in o;"))},
        .clean = c(top("import { dictHas, dictEmpty } from \"zttp:collections\";\nfunction f(): boolean {\n  const d: Dict<string, number> = dictEmpty();\n  return dictHas(d, \"a\");\n}")),
    },
    .{
        .key = "Unary `+`",
        .refused = &.{r("+", body("  const s = \"1\";\n  const n = +s;"))},
        .clean = c(body("  const n = parseInt(\"1\");")),
    },
    .{
        .key = "Unary `void`",
        .refused = &.{r("void", body("  const u = void 0;"))},
        .clean = c(body("  const u = undefined;")),
    },
    .{
        .key = "`delete`",
        .refused = &.{r("delete", body("  const o = { a: 1, b: 2 };\n  delete o.a;"))},
        .clean = c(body("  const o = { b: 2 };")),
    },
    .{
        .key = "`new`",
        .refused = &.{r("new", body("  const d = new Date();"))},
        .clean = c(body("  const d = Date.now();")),
    },
    .{
        .key = "Regex literals and the `RegExp` global",
        .refused = &.{
            r("RegExp", body("  const re = /a/;")),
            r("RegExp", body("  const re = RegExp(\"a\");")),
        },
        .clean = c(body("  const s = \"abc\";\n  const b = s.includes(\"a\");")),
    },
    .{
        .key = "Template interpolation `` `n=${n}` ``",
        .refused = &.{r("`n=${n}`", body("  const n = 1;\n  const s = `n=${n}`;"))},
        .clean = c(body("  const n = 1;\n  const s = [\"n=\", String(n)].join(\"\");\n  const t = `plain`;")),
    },
    .{
        .key = "`+` with a string operand",
        .refused = &.{r("+", body("  const s = \"a\";\n  const t = s + \"b\";"))},
        .clean = c(body("  const s = \"a\";\n  const t = [s, \"b\"].join(\"\");")),
    },
    .{
        .key = "`+` with a boolean, optional, or untyped operand",
        .refused = &.{
            r("+", body("  const b = true;\n  const n = b + 1;")),
            r("+", body("  const o: number | undefined = undefined;\n  const n = o + 1;")),
        },
        .clean = c(body("  const o: number | undefined = undefined;\n  const n = (o ?? 0) + 1;")),
    },
    .{
        .key = "`-`, `*`, `/`, `%`, or unary `-` on a non-number",
        .refused = &.{
            r("-", body("  const a = \"a\" - 1;")),
            r("*", body("  const a = \"a\" * 1;")),
            r("/", body("  const a = \"a\" / 1;")),
            r("%", body("  const a = \"a\" % 1;")),
            r("-", body("  const a = -\"a\";")),
        },
        .clean = c(body("  const a = 2 * 3 - 1;")),
    },
    .{
        .key = "A non-boolean condition in `if`, `assert`, or `?:`",
        .refused = &.{
            r("if", body("  const n = 1;\n  if (n) {\n    const y = n;\n  }")),
            r("assert", assert_import ++ body("  const n = 1;\n  assert(n);")),
            r("?:", body("  const n = 1;\n  const a = n ? 1 : 2;")),
        },
        .clean = c(body("  const n = 1;\n  if (n > 0) {\n    const y = n;\n  }")),
    },
    .{
        .key = "A non-boolean operand of `&&`, `||`, or `!`",
        .refused = &.{
            r("&&", body("  const n = 1;\n  const a = n && true;")),
            r("||", body("  const n = 1;\n  const a = n || true;")),
            r("!", body("  const n = 1;\n  const a = !n;")),
        },
        .clean = c(body("  const n = 1;\n  const a = n > 0 && true;")),
    },
    .{
        .key = "`|>`",
        .refused = &.{r("|>", body("  const a = 1 |> String;"))},
        .clean = c(body("  const a = String(1);")),
    },
    .{
        .key = "`pipe()` and `guard()`",
        .refused = &.{
            r("pipe()", body("  const a = pipe(1, String);")),
            r("guard()", body("  const a = guard(1);")),
        },
        .clean = c(body("  const a = String(1);")),
    },
    .{
        .key = "Optional call `f?.()`",
        .refused = &.{r("f?.()", top("function g(f: (() => number) | undefined): number {\n  return f?.();\n}"))},
        .clean = c(top("function g(f: () => number): number {\n  return f();\n}")),
    },
    .{
        .key = "Optional computed access `xs?.[i]`",
        .refused = &.{r("xs?.[i]", top("function g(xs: number[] | undefined): number | undefined {\n  return xs?.[0];\n}"))},
        .clean = c(top("function g(xs: number[] | undefined): number | undefined {\n  if (xs === undefined) {\n    return undefined;\n  }\n  return xs[0];\n}")),
    },
    .{
        .key = "An effectful arm in `a ? b : c`",
        .refused = &.{r("a ? b : c", top("import { env } from \"zttp:env\";\nfunction g(a: boolean): string | undefined {\n  return a ? env(\"A\") : \"b\";\n}"))},
        .clean = c(top("import { env } from \"zttp:env\";\nfunction g(a: boolean): string | undefined {\n  const e = env(\"A\");\n  return a ? e : \"b\";\n}")),
    },
    .{
        .key = "A conditional expression as an arm of another conditional",
        .refused = &.{r("", top("function g(a: boolean, b: boolean): number {\n  return a ? 1 : b ? 2 : 3;\n}"))},
        .clean = c(top("function g(a: boolean, b: boolean): number {\n  if (a) {\n    return 1;\n  }\n  return b ? 2 : 3;\n}")),
    },
    .{
        .key = "A boolean compared to a boolean literal, such as `x === true`",
        .refused = &.{r("x === true", top("function g(x: boolean): boolean {\n  return x === true;\n}"))},
        .clean = c(top("function g(x: boolean): boolean {\n  return x;\n}")),
    },
};

const route_probe_prefix = "import { routerMatch } from \"zttp:router\";\nfunction a(req: Request): Response {\n  return Response.text(\"a\");\n}\nfunction b(req: Request): Response {\n  return Response.text(\"b\");\n}\n";
const route_probe_suffix = "\nfunction dispatch(req: Request): Response {\n  const found = routerMatch(routes, req);\n  if (found !== undefined) {\n    return found.handler(req);\n  }\n  return Response.text(\"none\");\n}";

const refusal_rows_b = [_]RefusalRow{
    // ----- Records, Arrays, And Strings -----
    .{
        .key = "Object literal shorthand `{ value }`",
        .refused = &.{r("{ value }", body("  const value = 1;\n  const o = { value };"))},
        .clean = c(body("  const value = 1;\n  const o = { value: value };")),
    },
    .{
        .key = "Object methods, getters, and setters",
        .refused = &.{
            r("", body("  const o = {\n    m() {\n      return 1;\n    },\n  };")),
            r("", body("  const o = {\n    get a() {\n      return 1;\n    },\n  };")),
            r("", body("  const o = {\n    set a(v: number) {\n    },\n  };")),
        },
        .clean = c(top("function m(): number {\n  return 1;\n}")),
    },
    .{
        .key = "A computed record key `{ [k]: v }`",
        .refused = &.{r("{ [k]: v }", body("  const k = \"a\";\n  const o = { [k]: 1 };"))},
        .clean = c(body("  const o = { a: 1 };")),
    },
    .{
        .key = "A numeric record key `{ 1: \"a\" }`",
        .refused = &.{r("{ 1: \"a\" }", body("  const o = { 1: \"a\" };"))},
        .clean = c(body("  const o = { one: \"a\" };")),
    },
    .{
        .key = "A quoted record key that is a name, such as `{ \"a\": 1 }`",
        .refused = &.{
            r("{ \"a\": 1 }", top("function g(): number {\n  const o = { \"a\": 1 };\n  return o.a;\n}")),
            r("{ \"a\": 1 }", body("  const o = { b: 2, \"class\": 1 };")),
        },
        .clean = c(body("  const o = { \"Content-Type\": \"a\", \"GET /x\": \"b\", \"1a\": \"c\", a: \"d\" };")),
    },
    .{
        .key = "A key that an earlier key of the same object literal already names, such as `{ a: 1, a: 2 }`",
        .refused = &.{
            r("{ a: 1, a: 2 }", body("  const o = { a: 1, a: 2 };")),
            r("{ a: 1, a: 2 }", body("  const o = { \"a b\": 1, \"a\\u0020b\": 2 };")),
        },
        .clean = c(body("  const base = { a: 1 };\n  const o = { ...base, b: 2, c: { a: 3, b: 4 } };")),
    },
    .{
        .key = "An object spread after an explicit key, or a second spread",
        .refused = &.{
            r("", body("  const base = { a: 1 };\n  const o = { x: 1, ...base };")),
            r("", body("  const base = { a: 1 };\n  const o = { ...base, ...base };")),
        },
        .clean = c(body("  const base = { a: 1 };\n  const o = { ...base, x: 1 };")),
    },
    .{
        .key = "An object spread with no explicit field after it, such as `{ ...o }`",
        .refused = &.{
            r("{ ...o }", body("  const o = { a: 1 };\n  const p = { ...o };")),
        },
        .clean = c(body("  const o = { a: 1 };\n  const p = { ...o, a: 2 };")),
    },
    .{
        .key = "Dynamic property access `obj[key]`",
        .refused = &.{r("obj[key]", top("function g(obj: { a: number }, key: string): number {\n  return obj[key];\n}"))},
        .clean = c(top("function g(obj: { a: number }): number {\n  return obj.a;\n}")),
    },
    .{
        .key = "A string-literal read of a key that is a name, such as `r[\"a\"]`",
        .refused = &.{r("r[\"a\"]", top("function g(): number {\n  const r = { a: 1 };\n  return r[\"a\"];\n}"))},
        .clean = c(top("function g(): number {\n  const r = { a: 1 };\n  return r.a;\n}")),
    },
    .{
        .key = "`Object.assign`, `Object.freeze`, and `Object.isFrozen`",
        .refused = &.{
            r("Object.assign", body("  const o = Object.assign({ a: 1 }, { b: 2 });")),
            r("Object.freeze", body("  const o = Object.freeze({ a: 1 });")),
            r("Object.isFrozen", body("  const o = Object.isFrozen({ a: 1 });")),
        },
        .clean = c(body("  const base = { a: 1 };\n  const o = { ...base, b: 2 };")),
    },
    .{
        .key = "A member that the runtime does not hold, such as `n.toFixed(2)` or `n.toString()`",
        .refused = &.{
            r("n.toFixed(2)", body("  const n = 1;\n  const s = n.toFixed(2);")),
            r("n.toString()", body("  const n = 1;\n  const s = n.toString();")),
        },
        .clean = c(body("  const n = 1;\n  const s = String(n);")),
    },
    .{
        .key = "The array members `forEach`, `pop`, `shift`, `unshift`, `splice`, `toReversed`, and `concat`, and the string member `substring`",
        .refused = &.{
            r("forEach", body("  const xs: number[] = [1, 2];\n  xs.forEach((x: number): undefined => undefined);")),
            r("pop", body("  const xs: number[] = [1, 2];\n  const a = xs.pop();")),
            r("shift", body("  const xs: number[] = [1, 2];\n  const a = xs.shift();")),
            r("unshift", body("  const xs: number[] = [1, 2];\n  const a = xs.unshift(0);")),
            r("splice", body("  const xs: number[] = [1, 2];\n  const a = xs.splice(0, 1);")),
            r("toReversed", body("  const xs: number[] = [1, 2];\n  const a = xs.toReversed();")),
            r("concat", body("  const xs: number[] = [1, 2];\n  const a = xs.concat([3]);")),
            r("substring", body("  const s = \"abc\";\n  const a = s.substring(1);")),
        },
        .clean = c(body("  const xs: number[] = [1, 2];\n  const a = [...xs, 3];\n  const s = \"abc\";\n  const b = s.slice(1);")),
    },
    .{
        .key = "A member that an ambient value does not hold, such as `Object.create`, `Object.defineProperty`, `Object.fromEntries`, `Object.hasOwn`, `Array.from`, `Array.of`, or `h.foo`",
        .refused = &.{
            r("Object.create", top("function g(): unknown {\n  return Object.create(null);\n}")),
            r("Object.defineProperty", top("function g(): unknown {\n  const o = { a: 1 };\n  Object.defineProperty(o, \"a\", 1);\n  return o;\n}")),
            r("Object.fromEntries", top("function g(): unknown {\n  return Object.fromEntries([[\"a\", 1]]);\n}")),
            r("Object.hasOwn", top("function g(): boolean {\n  return Object.hasOwn({ a: 1 }, \"a\");\n}")),
            r("Array.from", top("function g(xs: number[]): number[] {\n  return Array.from(xs);\n}")),
            r("Array.of", top("function g(): number[] {\n  return Array.of(1);\n}")),
            r("h.foo", body("  const a = h.foo;")),
        },
        .clean = c(top("function g(): string[] {\n  return Object.keys({ a: 1 });\n}")),
    },
    .{
        .key = "`Number.parseInt` and `Number.parseFloat`",
        .refused = &.{
            r("Number.parseInt", top("function g(): number {\n  return Number.parseInt(\"1\");\n}")),
            r("Number.parseFloat", top("function g(): number {\n  return Number.parseFloat(\"1\");\n}")),
        },
        .clean = c(body("  const n = parseInt(\"1\");")),
    },
    .{
        .key = "An array member call with an argument list that spec 6.5 does not give, such as `xs.slice(1)`, `xs.slice()`, `xs.toSorted()`, `xs.join()`, `xs.reduce(f)`, or `xs.indexOf(v, i)`, and a callback with a third parameter, such as `xs.map((x, i, all) => x)`",
        .refused = &.{
            arr_call("xs.slice(1)", "xs.slice(1)"),
            arr_call("xs.slice()", "xs.slice()"),
            arr_call("xs.toSorted()", "xs.toSorted()"),
            r("xs.join()", top("function g(xs: string[]): string {\n  return xs.join();\n}")),
            arr_call("xs.reduce(f)", "xs.reduce((a: number, b: number): number => a)"),
            arr_call("xs.indexOf(v, i)", "xs.indexOf(1, 0)"),
            arr_call("xs.map((x, i, all) => x)", "xs.map((x: number, i: number, all: number[]): number => x)"),
        },
        .clean = c(top("function g(xs: number[]): number {\n  const a = xs.slice(0, 1);\n  const b = xs.map((x: number, i: number): number => x + i);\n  return xs.reduce((acc: number, x: number, i: number): number => acc + x + i, 0);\n}")),
    },
    .{
        .key = "`join` on an array of non-strings, such as `[1, 2].join(\"\")`",
        .refused = &.{
            r("join", top("function g(xs: number[]): string {\n  return xs.join(\"\");\n}")),
            r("[1, 2].join(\"\")", top("function g(): string {\n  return [1, 2].join(\"\");\n}")),
        },
        .clean = c(top("function g(): string {\n  return [1, 2].map((x: number): string => String(x)).join(\"\");\n}")),
    },
    .{
        .key = "A builtin argument of a type that the builtin does not take, such as `Math.pow(true, 2)` or `Number(true)`",
        .refused = &.{
            r("Math.pow(true, 2)", top("function g(): number {\n  return Math.pow(true, 2);\n}")),
            r("Number(true)", top("function g(): number {\n  return Number(true);\n}")),
        },
        .clean = c(top("function g(): number {\n  return Math.pow(2, 3) + Number(\"12\");\n}")),
    },
    .{
        .key = "A builtin call with fewer arguments than the builtin requires or more than it accepts, such as `Math.floor()`, `Math.pow(2)`, `Object.keys()`, or `Math.floor(1, 2)`",
        .refused = &.{
            r("Math.floor()", top("function g(): number {\n  return Math.floor();\n}")),
            r("Math.pow(2)", top("function g(): number {\n  return Math.pow(2);\n}")),
            r("Object.keys()", top("function g(): string[] {\n  return Object.keys();\n}")),
            r("Math.floor(1, 2)", top("function g(): number {\n  return Math.floor(1, 2);\n}")),
        },
        .clean = c(top("function g(): number {\n  return Math.floor(1.5) + Math.pow(2, 3) + Object.keys({ a: 1 }).length;\n}")),
    },
    .{
        .key = "A numeric index read on a string, such as `s[0]`",
        .refused = &.{r("s[0]", body("  const s = \"abc\";\n  const c = s[0];"))},
        .clean = c(body("  const s = \"abc\";\n  const c = s.charAt(0);")),
    },
    .{
        .key = "An index read or a `length` read on `Bytes`, such as `b[0]` and `b.length`",
        .refused = &.{
            r("b[0]", top("function g(b: Bytes): number {\n  return b[0];\n}")),
            r("b.length", top("function g(b: Bytes): number {\n  return b.length;\n}")),
            r("length", top("function g(b: Bytes | string): number {\n  return b.length;\n}")),
            r("Bytes", body("  const b = requestBody(req);\n  const x = b[1];")),
        },
        .clean = c(top("import { byteAt, bytesLength } from \"zttp:bytes\";\nfunction g(b: Bytes): number {\n  return bytesLength(b) + (byteAt(b, 0) ?? 0);\n}")),
    },
    .{
        .key = "A member call on `unknown` or on a value with no known type",
        .refused = &.{r("unknown", top("function g(v: unknown): string {\n  return v.toUpperCase();\n}"))},
        .clean = c(top("function g(v: unknown): string {\n  if (typeof v === \"string\") {\n    return v.toUpperCase();\n  }\n  return \"\";\n}")),
    },
    .{
        .key = "A container write whose value does not fit the slot type",
        .refused = &.{r("", body("  const xs: number[] = [1];\n  xs[0] = \"a\";"))},
        .clean = c(body("  const xs: number[] = [1];\n  xs.push(2);")),
    },
    .{
        .key = "A write to a field that the type does not declare, such as `o.z = 1`",
        .refused = &.{
            r("o.z = 1", top("function g(): number {\n  const o = { a: 1 };\n  o.z = 1;\n  return o.a;\n}")),
            r("o.z = 1", top("type P = { a: number };\nfunction g(o: P): number {\n  o.z = 1;\n  return o.a;\n}")),
            r("o.z = 1", top("type P = { a: number; z: number };\ntype Q = { a: number };\nfunction g(o: P | Q): number {\n  o.z = 1;\n  return o.a;\n}")),
            r("o.z = 1", top("function g(xs: number[]): number {\n  xs.z = 1;\n  return 1;\n}")),
        },
        .clean = c(top("type P = { a: number; z: number };\nfunction g(o: P): number {\n  o.z = 1;\n  return o.a;\n}")),
    },
    .{
        .key = "`push` on a tuple",
        .refused = &.{r("push", body("  const t: [number, number] = [1, 2];\n  t.push(3);"))},
        .clean = c(body("  const t: number[] = [1, 2];\n  t.push(3);")),
    },
    .{
        .key = "A write to the `length` of a string, an array, or a tuple",
        .refused = &.{
            r("length", body("  const xs: number[] = [1, 2];\n  xs.length = 0;")),
            r("length", body("  const t: [number, number] = [1, 2];\n  t.length = 1;")),
            r("length", body("  const s = \"ab\";\n  s.length = 0;")),
        },
        .clean = c(body("  const xs: number[] = [1, 2];\n  const ys = xs.slice(0, 0);")),
    },
    .{
        .key = "A mutating method on a `readonly` array",
        .refused = &.{
            r("readonly", top("function g(xs: readonly number[]): number {\n  xs.push(1);\n  return 1;\n}")),
            r("readonly", top("function g(xs: readonly number[]): number {\n  xs[0] = 9;\n  return 1;\n}")),
            r("readonly", top("function g(t: readonly [number, number]): number {\n  t[0] = 5;\n  return 1;\n}")),
        },
        .clean = c(top("function g(xs: readonly number[]): number[] {\n  const ys: number[] = xs.slice(0, 1);\n  ys.push(1);\n  return ys;\n}")),
    },
    .{
        .key = "A write to a `readonly` field",
        .refused = &.{
            r("readonly", top("type R = { readonly a: number };\nfunction g(r: R): number {\n  r.a = 2;\n  return r.a;\n}")),
            r("readonly", top("type In = { readonly a: number };\ntype Out = { inner: In };\nfunction g(o: Out): number {\n  o.inner.a = 2;\n  return o.inner.a;\n}")),
            r("readonly", top("type R = { readonly a: number };\nfunction g(os: R[]): number {\n  for (const e of os) {\n    e.a = 7;\n  }\n  return 1;\n}")),
            r("readonly", top("type R = { readonly a: number };\nfunction g(o: R | undefined): number {\n  if (o !== undefined) {\n    o.a = 3;\n  }\n  return 1;\n}")),
            r("readonly", top("type R = { readonly a: number };\nfunction g(o: R, k: \"a\"): number {\n  o[k] = 3;\n  return 1;\n}")),
            r("readonly", top("type R = { readonly a: number };\nfunction g(o: R): number {\n  o[\"a\"] = 3;\n  return 1;\n}")),
        },
        .clean = c(top("type R = { readonly a: number };\nfunction g(r: R): R {\n  return { a: 2 };\n}")),
    },
    .{
        .key = "A write to `method`, `url`, `path`, `body`, or `headers` of a request, or to `status` or `ok` of a response",
        .refused = &.{
            r("method", top("function g(req: Request): string {\n  req.method = \"POST\";\n  return req.method;\n}")),
            r("url", top("function g(req: Request): string {\n  req.url = \"/x\";\n  return req.url;\n}")),
            r("path", top("function g(req: Request): string {\n  req.path = \"/x\";\n  return req.path;\n}")),
            r("body", top("function g(req: Request): string {\n  req.body = \"x\";\n  return req.url;\n}")),
            r("headers", top("function g(req: Request): string {\n  req.headers = { a: \"b\" };\n  return req.url;\n}")),
            r("status", top("function g(): Response {\n  const res = Response.text(\"a\");\n  res.status = 201;\n  return res;\n}")),
            r("ok", top("function g(): Response {\n  const res = Response.text(\"a\");\n  res.ok = false;\n  return res;\n}")),
        },
        .clean = c(top("function g(req: Request): Response {\n  const body = [req.body ?? \"\", \"x\"].join(\"\");\n  return Response.text(body, { status: 201 });\n}")),
    },
    .{
        .key = "A `dictEntries` round trip through `dictFromEntries` that changes only values or drops entries",
        .refused = &.{
            r("dictEntries", dict_round_trip),
            r("dictFromEntries", dict_round_trip),
        },
        .clean = c(dict_bulk),
    },
    .{
        .key = "A `reduce` over `dictEntries(d)`",
        .refused = &.{
            r("reduce", dict_reduce),
            r("dictEntries(d)", dict_reduce),
        },
        .clean = c(dict_bulk),
    },

    // ----- Null, Undefined, And Absence -----
    .{
        .key = "`null` where the type does not name `null`",
        .refused = &.{
            r("null", body("  const a: string = null;")),
            r("null", top("function g(a: string): string {\n  return a;\n}\nfunction h(): string {\n  return g(null);\n}")),
        },
        .clean = c(body("  const a: string | null = null;")),
    },
    .{
        .key = "`??` or `?.` on an operand whose type admits `null`, a generic parameter, or `unknown`",
        .refused = &.{
            r("??", body("  const name: string | null = req.url;\n  const shown = name ?? \"anonymous\";")),
            r("null", body("  const name: string | null = req.url;\n  const shown = name ?? \"anonymous\";")),
            r("?.", body("  const row: { name: string } | null = null;\n  const shown = row?.name;")),
            r("unknown", body("  const raw: unknown = req.url;\n  const shown = raw ?? \"anonymous\";")),
        },
        .clean = c(body("  const name: string | undefined = req.url;\n  const shown = name ?? \"anonymous\";")),
    },
    .{
        .key = "A read of a possibly absent value without a check",
        .refused = &.{
            r("", "import { env } from \"zttp:env\";\n" ++ head ++ "  const e = env(\"A\");\n  const n = String(e);\n  return Response.text(\"ok\");\n}\n"),
            r("", top("function g(a: string | undefined): string {\n  return a.toUpperCase();\n}")),
        },
        .clean = c("import { env } from \"zttp:env\";\n" ++ head ++ "  const e = env(\"A\");\n  if (e !== undefined) {\n    const n = e.length;\n  }\n  return Response.text(\"ok\");\n}\n"),
    },
    .{
        .key = "A call result with an implicit `unknown` type",
        .refused = &.{r("unknown", top("function g(cb: unknown): number {\n  const v = cb(1);\n  return 1;\n}"))},
        .clean = c(top("function g(cb: (n: number) => number): number {\n  const v = cb(1);\n  return v;\n}")),
    },

    // ----- Match -----
    .{
        .key = "A legacy brace `match` expression",
        .refused = &.{r("match", top("function g(n: number): number {\n  return match (n) { when 1: 1, default: 0 };\n}"))},
        .clean = c(top(complete_command)),
    },
    .{
        .key = "A `default` arm before a `when` arm, or a second `default` arm",
        .refused = &.{
            r("default", top("function g(n: number): number {\n  return match (n) {\n    default: 0\n    when 1: 1\n  };\n}")),
            r("when", top("function g(n: number): number {\n  return match (n) {\n    default: 0\n    when 1: 1\n  };\n}")),
            r("default", top("function g(n: number): number {\n  return match (n) {\n    when 1: 1\n    default: 0\n    default: 2\n  };\n}")),
        },
        .clean = c(top(complete_command)),
    },
    .{
        .key = "A type descriptor below the top level of a pattern, such as `{ v: P.string }`",
        .refused = &.{r("{ v: P.string }", top("import { match, P } from \"zttp:core\";\ntype R = { v: string | number };\nfunction g(r: R): number {\n  return match(r).with({ v: P.string }, () => 1).otherwise(() => 0);\n}"))},
        .clean = c(top("import { match, P } from \"zttp:core\";\ntype R = { v: string | number };\nfunction g(r: R): number {\n  const v = r.v;\n  return match(v).with(P.string, () => 1).otherwise(() => 0);\n}")),
    },
    .{
        .key = "`when _:`",
        .refused = &.{r("when _:", top("function g(n: number): number {\n  return match (n) {\n    when _: 0\n  };\n}"))},
        .clean = c(top(match_import ++ "function g(n: number): number {\n  return match(n).otherwise(() => 0);\n}")),
    },
    .{
        .key = "A `match` subject that is not a name or a member path, such as `match(g())`, `match(xs[0])`, or `match(r.a?.b)`",
        .refused = &.{
            r("match", top(match_import ++ g_fn ++ "function h(): number {\n  return match(g()).otherwise(() => 0);\n}")),
            r("match(g())", top(match_import ++ g_fn ++ "function h(): number {\n  return match(g()).otherwise(() => 0);\n}")),
            r("match(xs[0])", top(match_import ++ "function h(xs: number[]): number {\n  return match(xs[0]).otherwise(() => 0);\n}")),
            r("match(r.a?.b)", top(match_import ++ "type R = { a?: { b: number } };\nfunction h(r: R): number {\n  return match(r.a?.b).otherwise(() => 0);\n}")),
        },
        .clean = c(top(match_import ++ g_fn ++ "function h(): number {\n  const v = g();\n  return match(v).with(1, () => 1).otherwise(() => 0);\n}")),
    },
    .{
        .key = "An `.otherwise(...)` after full coverage of a closed union, or a duplicate `.with(...)` arm",
        .refused = &.{
            r(".otherwise(...)", top(command_type ++ "function g(c: Cmd): string {\n  return match(c).with({ kind: \"a\" }, (a) => a.text).with({ kind: \"b\" }, (b) => b.text).otherwise(() => \"\");\n}")),
            r(".with(...)", top(match_import ++ "function g(n: number): number {\n  return match(n).with(1, () => 1).with(1, () => 2).otherwise(() => 0);\n}")),
        },
        .clean = c(top(complete_command)),
    },
    .{
        .key = "A `match` that does not cover every case, in a statement or a `const`",
        .refused = &.{
            r("match", top(command_type ++ "function g(c: Cmd): string {\n  const v = match(c).with({ kind: \"a\" }, (a) => a.text).exhaustive();\n  return \"x\";\n}")),
            r("const", top(match_import ++ "function g(n: number): string {\n  const v = match(n).with(1, () => \"a\").exhaustive();\n  return \"x\";\n}")),
        },
        .clean = c(top(match_import ++ "function g(n: number): string {\n  const v = match(n).with(1, () => \"a\").otherwise(() => \"b\");\n  return v;\n}")),
    },
    .{
        .key = "A `match` that does not cover every case, as the return value",
        .refused = &.{r("match", top(command_type ++ "function g(c: Cmd): string {\n  return match(c).with({ kind: \"a\" }, (a) => a.text).exhaustive();\n}"))},
        .clean = c(top(complete_command)),
    },

    // ----- Types -----
    .{
        .key = "`any` in any position",
        .refused = &.{r("any", top("function g(a: any): number {\n  return 1;\n}"))},
        .clean = c(top("function g(a: unknown): number {\n  return 1;\n}")),
    },
    .{
        .key = "`x as T`",
        .refused = &.{r("x as T", body("  const v: unknown = 1;\n  const n = v as number;"))},
        .clean = c(body("  const v: unknown = 1;\n  if (typeof v === \"number\") {\n    const n: number = v;\n  }")),
    },
    .{
        .key = "The angle-bracket assertion `<T>x`",
        .refused = &.{r("<T>x", body("  const v: unknown = 1;\n  const n = <number>v;"))},
        .clean = c(body("  const v: unknown = 1;\n  if (typeof v === \"number\") {\n    const n: number = v;\n  }")),
    },
    .{
        .key = "`x satisfies T`",
        .refused = &.{r("x satisfies T", body("  const n = 1 satisfies number;"))},
        .clean = c(body("  const n: number = 1;")),
    },
    .{
        .key = "`Array<T>`",
        .refused = &.{r("Array<T>", body("  const xs: Array<number> = [1];"))},
        .clean = c(body("  const xs: number[] = [1];")),
    },
    .{
        .key = "`ReadonlyArray<T>`",
        .refused = &.{r("ReadonlyArray<T>", body("  const xs: ReadonlyArray<number> = [1];"))},
        .clean = c(body("  const xs: readonly number[] = [1];")),
    },
    .{
        .key = "The `void` type",
        .refused = &.{r("void", top("function g(): void {\n}"))},
        .clean = c(top("function g(): undefined {\n  return undefined;\n}")),
    },
    .{
        .key = "A raw built-in open type in an exported parameter or return",
        .refused = &.{
            r("", top("export function g(a: string): string {\n  return a;\n}")),
            r("", top("export function g(): Proof<string, \"deterministic\"> {\n  return \"a\";\n}")),
            r("", top("type B<T> = Proof<T, \"deterministic\">;\nexport function g(): B<string> {\n  return \"a\";\n}")),
        },
        .clean = c(top(nominal_alias ++ "type B<T> = Proof<T, \"deterministic\">;\nexport function g(a: Id): B<Id> {\n  return a;\n}")),
    },
    .{
        .key = "A recursive alias with a cycle that does not pass through a record, tuple, array, or `Dict`",
        .refused = &.{
            r("Dict", top("type A = A | number;\nconst value: A = 1;")),
            r("Dict", top("type A = A | number;")),
            r("Dict", top("type A<X> = A<X> | X;")),
        },
        .clean = c(top("type A = { next: A | undefined };\nconst value: A = { next: undefined };")),
    },
    .{
        .key = "A type predicate whose body does not prove the predicate",
        .refused = &.{r("", top("function isStr(x: unknown): x is string {\n  return true;\n}"))},
        .clean = c(top("function isStr(x: unknown): x is string {\n  return typeof x === \"string\";\n}")),
    },
    .{
        .key = "A wrong number of explicit type arguments, such as `Box<number, string>` and a bare `Box` for `type Box<T> = { value: T };`, or a violated constraint",
        .refused = &.{
            r("Box<number, string>", top(plain_box_alias ++ "function g(b: Box<number, string>): number {\n  return 1;\n}")),
            r("Box<number, string>", top(plain_box_alias ++ "type Two = Box<number, string>;")),
            r("Box", top(plain_box_alias ++ "function g(b: Box): number {\n  return 1;\n}")),
            r("type Box<T> = { value: T };", top("function f<T>(a: T): T {\n  return a;\n}\nconst r1 = f<string, number>(\"a\");")),
            r("type Box<T> = { value: T };", top("function f<T extends string>(a: T): T {\n  return a;\n}\nconst r1 = f<number>(1);")),
        },
        .clean = c(top(plain_box_alias ++ "function g(b: Box<number>): number {\n  return 1;\n}\nfunction f<T>(a: T): T {\n  return a;\n}\nconst r1 = f<string>(\"a\");")),
    },
    .{
        .key = "A ninth type parameter in one generic declaration, such as `function f<A, B, C, D, E, F, G, H, I>(a: A): A`",
        .refused = &.{
            r("function f<A, B, C, D, E, F, G, H, I>(a: A): A", top("function f<A, B, C, D, E, F, G, H, I>(a: A): A {\n  return a;\n}")),
        },
        .clean = c(top("function f<A, B, C, D, E, F, G, H>(a: A): A {\n  return a;\n}")),
    },
    .{
        .key = "A Dict key type other than string or number, such as `Dict<boolean, string>`, `Dict<undefined, string>`, `Dict<unknown, string>`, and `Dict<string | undefined, string>`",
        .refused = &.{
            r("Dict<boolean, string>", paramText("Dict<boolean, string>")),
            r("Dict<undefined, string>", paramText("Dict<undefined, string>")),
            r("Dict<unknown, string>", paramText("Dict<unknown, string>")),
            r("Dict<string | undefined, string>", paramText("Dict<string | undefined, string>")),
        },
        .clean = param("Dict<string, number>"),
    },
    .{
        .key = "A generic alias argument that breaks the constraint of its parameter, such as `Box<number>` for `type Box<T extends string> = { value: T };`",
        .refused = &.{
            r("Box<number>", top(box_alias ++ "function g(b: Box<number>): number {\n  return 1;\n}")),
            r("Box<number>", top(box_alias ++ "const v: Box<number> = { value: 1 };")),
            r("Box<number>", top(box_alias ++ "function g(): Box<number> {\n  return { value: 1 };\n}")),
            r("Box<number>", top(box_alias ++ "type Holder = { box: Box<number> };\nfunction g(h: Holder): number {\n  return 1;\n}")),
            r("Box<number>", top(box_alias ++ "function g(xs: Box<number>[]): number {\n  return 1;\n}")),
            r("Box<number>", top(box_alias ++ "function g(u: Box<number> | undefined): number {\n  return 1;\n}")),
            r("Box<number>", top(box_alias ++ "function g(f: (b: Box<number>) => number): number {\n  return 1;\n}")),
            r("Box<number>", top(box_alias ++ "type Wrapped = Box<number>;\nfunction g(w: Wrapped): number {\n  return 1;\n}")),
            r("type Box<T extends string> = { value: T };", top("type Bag<K extends DictKey, V> = Dict<K, V>;\nfunction g(b: Bag<boolean, string>): number {\n  return 1;\n}")),
            r("type Box<T extends string> = { value: T };", top(box_alias ++ "function g<T>(b: Box<T>): number {\n  return 1;\n}")),
            r("type Box<T extends string> = { value: T };", top(box_alias ++ "function g<T extends number>(b: Box<T>): number {\n  return 1;\n}")),
            r("type Box<T extends string> = { value: T };", top(box_alias ++ "type Wrap<U> = Box<U>;\nfunction g(w: Wrap<\"a\">): number {\n  return 1;\n}")),
        },
        .clean = c(top(box_alias ++ "type Wrap<U extends string> = Box<U>;\nfunction g(b: Box<string>): number {\n  return 1;\n}\nfunction h<T extends string>(b: Box<T>): number {\n  return 1;\n}\nfunction k(w: Wrap<\"a\">): number {\n  return 1;\n}")),
    },

    // ----- Ambient Names And Effects -----
    .{
        .key = "A value name outside the ambient namespace, such as `console`, `process`, `globalThis`, or `Symbol`",
        .refused = &.{
            r("console", body("  console.log(\"x\");")),
            r("process", body("  const p = process;")),
            r("globalThis", body("  const g = globalThis;")),
            r("Symbol", body("  const s = Symbol;")),
        },
        .clean = c(top("import { env } from \"zttp:env\";\nfunction g(): string | undefined {\n  return env(\"A\");\n}")),
    },
    .{
        .key = "`Boolean(x)`",
        .refused = &.{r("Boolean(x)", body("  const a = Boolean(1);"))},
        .clean = c(body("  const a = 1 > 0;")),
    },
    .{
        .key = "`Headers`",
        .refused = &.{r("Headers", body("  const a = Headers;"))},
        .clean = c(top("function g(req: Request): string | undefined {\n  return req.headers[\"x-a\"];\n}")),
    },
    .{
        .key = "`eval`, `Proxy`, and `Reflect`",
        .refused = &.{
            r("eval", body("  const a = eval(\"1\");")),
            r("Proxy", body("  const a = Proxy;")),
            r("Reflect", body("  const a = Reflect;")),
        },
        .clean = c(top("function f(x: number): number {\n  return x;\n}")),
    },
    .{
        .key = "A capability call with a dynamic argument, such as a computed env key",
        .refused = &.{r("", top("import { env } from \"zttp:env\";\nfunction g(k: string): string | undefined {\n  return env(k);\n}"))},
        .clean = c(top("import { env } from \"zttp:env\";\nfunction g(): string | undefined {\n  return env(\"A\");\n}")),
    },
};

const refusal_rows_c = [_]RefusalRow{
    // ----- Request, Response, And JSON -----
    .{
        .key = "A Response init member other than `status` and `headers`",
        .refused = &.{
            r("status", body("  const a = Response.text(\"x\", { status: 200, cache: \"no\" });")),
            r("headers", body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"b\" }, cache: \"no\" });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { status: 201, headers: { \"x-a\": \"b\" } });")),
    },
    .{
        .key = "A Response init `headers` member that is not a record of string members, or whose names the checker cannot see, such as a string or a Dict",
        .refused = &.{
            r("headers", body("  const a = Response.text(\"x\", { headers: \"x\" });")),
            r("headers", body("  const d: Dict<string> = {};\n  const a = Response.text(\"x\", { headers: d });")),
        },
        .clean = c(body("  const init = { headers: { \"cache-control\": \"no-store\" } };\n  const a = Response.text(\"x\", init);")),
    },
    .{
        .key = "A Response header whose value is optional or is not a string, such as the number 1",
        .refused = &.{
            r("", body("  const a = Response.text(\"x\", { headers: { \"x-a\": 1 } });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { headers: { \"x-a\": String(1) } });")),
    },
    .{
        .key = "A Response header name that is not an HTTP token, such as a name with a space",
        .refused = &.{
            r("", body("  const a = Response.text(\"x\", { headers: { \"x a\": \"b\" } });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"b\" } });")),
    },
    .{
        .key = "A reserved Response header name: `content-type`, `content-length`, `connection`, `transfer-encoding`, `keep-alive`, `upgrade`, `te`, `trailer`, `proxy-`, `zttp-`, or `x-zttp-` (the last three are name prefixes)",
        .refused = &.{
            r("content-type", body("  const a = Response.text(\"x\", { headers: { \"content-type\": \"1\" } });")),
            r("content-length", body("  const a = Response.text(\"x\", { headers: { \"content-length\": \"1\" } });")),
            r("connection", body("  const a = Response.text(\"x\", { headers: { connection: \"1\" } });")),
            r("transfer-encoding", body("  const a = Response.text(\"x\", { headers: { \"transfer-encoding\": \"1\" } });")),
            r("keep-alive", body("  const a = Response.text(\"x\", { headers: { \"keep-alive\": \"1\" } });")),
            r("upgrade", body("  const a = Response.text(\"x\", { headers: { upgrade: \"1\" } });")),
            r("te", body("  const a = Response.text(\"x\", { headers: { te: \"1\" } });")),
            r("trailer", body("  const a = Response.text(\"x\", { headers: { trailer: \"1\" } });")),
            r("proxy-", body("  const a = Response.text(\"x\", { headers: { \"proxy-a\": \"1\" } });")),
            r("zttp-", body("  const a = Response.text(\"x\", { headers: { \"zttp-a\": \"1\" } });")),
            r("x-zttp-", body("  const a = Response.text(\"x\", { headers: { \"x-zttp-a\": \"1\" } });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { headers: { \"x-request-id\": \"1\" } });")),
    },
    .{
        .key = "Two Response header names that differ only in case, such as \"x-a\" and \"X-A\"",
        .refused = &.{
            r("", body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"1\", \"X-A\": \"2\" } });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"1\", \"x-b\": \"2\" } });")),
    },
    .{
        .key = "A Response header value that is a literal with a CR, LF, or NUL",
        .refused = &.{
            r("", body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"1\\r\\n2\" } });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { headers: { \"x-a\": \"1 2\" } });")),
    },
    .{
        .key = "A Response init that is not a record, or a `status` that is not a number",
        .refused = &.{
            r("status", body("  const a = Response.text(\"x\", 404);")),
            r("status", body("  const a = Response.text(\"x\", { status: \"404\" });")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { status: 404 });")),
    },
    .{
        .key = "`Response.redirect(url, { status: 301 })`",
        .refused = &.{r("Response.redirect(url, { status: 301 })", body("  const a = Response.redirect(\"/x\", { status: 301 });"))},
        .clean = c(body("  const a = Response.redirect(\"/x\", 301);")),
    },
    .{
        .key = "A literal `status` that is an integer outside 100 to 599, a negated integer, or a float, such as `{ status: 700 }`, `{ status: -1 }`, `{ status: 200.5 }`, or `Response.redirect(url, 700)`",
        .refused = &.{
            r("{ status: 700 }", body("  const a = Response.text(\"x\", { status: 700 });")),
            r("status", body("  const a = Response.text(\"x\", { status: 99 });")),
            r("{ status: -1 }", body("  const a = Response.text(\"x\", { status: -1 });")),
            r("{ status: 200.5 }", body("  const a = Response.text(\"x\", { status: 200.5 });")),
            r("status", body("  const S = 700;\n  const a = Response.text(\"x\", { status: S });")),
            r("Response.redirect(url, 700)", body("  const a = Response.redirect(\"/x\", 700);")),
        },
        .clean = c(body("  const a = Response.text(\"x\", { status: 599 });\n  const b = Response.redirect(\"/a\", 301);")),
    },
    .{
        .key = "A `Response.text` or `Response.html` body, or a `Response.redirect` URL, that is not a string, such as `Response.text(1)`",
        .refused = &.{
            r("Response.text(1)", body("  const a = Response.text(1);")),
            r("Response.text", body("  const a = Response.text(1);")),
            r("Response.html", top("function g(u: string | undefined): Response {\n  return Response.html(u);\n}")),
            r("Response.redirect", body("  const a = Response.redirect(1, 301);")),
        },
        .clean = c(body("  const a = Response.text(String(1));\n  const b = Response.redirect(\"/a\", 301);")),
    },
    .{
        .key = "`h` with a first argument that is not a tag name or a component function, such as `h(req, \"authorization\")`",
        .refused = &.{
            r("h", top("function g(tag: unknown): Response {\n  return Response.html(renderToString(h(tag, {})));\n}")),
            r("h(req, \"authorization\")", body("  const a = renderToString(h(req, \"authorization\"));")),
        },
        .clean = c(top("function Title(props: unknown): unknown {\n  return h(\"h1\", null, \"Title\");\n}\nfunction g(): Response {\n  return Response.html(renderToString(h(\"main\", {}, h(Title, {}), \"text\")));\n}")),
    },
    .{
        .key = "`h` with a second argument that is not a record of attributes, such as `h(\"p\", \"text\")`, `h(\"ul\", [\"a\"])`, or `h(\"p\", undefined)`",
        .refused = &.{
            r("h", top("function g(attributes: unknown): Response {\n  return Response.html(renderToString(h(\"p\", attributes)));\n}")),
            r("h(\"p\", \"text\")", body("  const a = renderToString(h(\"p\", \"text\"));")),
            r("h(\"ul\", [\"a\"])", body("  const a = renderToString(h(\"ul\", [\"a\"]));")),
            r("h(\"p\", undefined)", body("  const a = renderToString(h(\"p\", undefined));")),
        },
        .clean = c(body("  const a = renderToString(h(\"p\", null, \"text\"));")),
    },
    .{
        .key = "The result of `h` as text, such as `Response.html(h(\"p\", {}))` or `String(h(\"p\", {}))`",
        .refused = &.{
            r("h", top("function shout(s: string): string {\n  return s.toUpperCase();\n}\nfunction g(): string {\n  return shout(h(\"p\", {}));\n}")),
            r("Response.html(h(\"p\", {}))", body("  const a = Response.html(h(\"p\", {}));")),
            r("String(h(\"p\", {}))", body("  const a = String(h(\"p\", {}));")),
        },
        .clean = c(body("  const a = Response.html(renderToString(h(\"p\", {})));")),
    },
    .{
        .key = "A `Response.json` payload that JSON cannot carry, such as `Dict<number, string>`",
        .refused = &.{
            r("Response.json", top("import { dictEmpty } from \"zttp:collections\";\nfunction g(): Response {\n  const d: Dict<number, string> = dictEmpty();\n  return Response.json(d);\n}")),
            r("Dict<number, string>", top("import { dictEmpty } from \"zttp:collections\";\nfunction g(): Response {\n  const d: Dict<number, string> = dictEmpty();\n  return Response.json(d);\n}")),
        },
        .clean = c(top("import { dictEmpty } from \"zttp:collections\";\nfunction g(): Response {\n  const d: Dict<string, string> = dictEmpty();\n  return Response.json(d);\n}")),
    },
    .{
        .key = "`stringifyJson` of a value that JSON cannot carry, such as a function or a `Dict<number, string>`",
        .refused = &.{
            r("stringifyJson", top("import { stringifyJson } from \"zttp:json\";\nfunction f(x: number): number {\n  return x;\n}\nfunction g(): boolean {\n  const s = stringifyJson(f);\n  return s.ok;\n}")),
            r("Dict<number, string>", top("import { stringifyJson } from \"zttp:json\";\nimport { dictEmpty } from \"zttp:collections\";\nfunction g(): boolean {\n  const d: Dict<number, string> = dictEmpty();\n  const s = stringifyJson(d);\n  return s.ok;\n}")),
        },
        .clean = c(top("import { stringifyJson } from \"zttp:json\";\nimport { dictEmpty } from \"zttp:collections\";\nfunction g(): boolean {\n  const d: Dict<string, string> = dictEmpty();\n  const s = stringifyJson(d);\n  return s.ok;\n}")),
    },
    .{
        .key = "A member or index read on the `.value` of `requestJson(req)`",
        .refused = &.{
            r(".value", body("  const j = requestJson(req);\n  if (j.ok) {\n    const n = j.value.name;\n  }")),
            r("requestJson(req)", body("  const j = requestJson(req);\n  if (j.ok) {\n    const n = j.value[0];\n  }")),
        },
        .clean = c(top("import { dictGet } from \"zttp:collections\";\nfunction g(req: Request): unknown {\n  const j = requestJson(req);\n  if (j.ok) {\n    const v: unknown = j.value;\n    if (isDict(v)) {\n      return dictGet(v, \"name\");\n    }\n  }\n  return undefined;\n}")),
    },
    .{
        .key = "`JSON.parse`, `JSON.stringify`, and `JSON.tryParse`",
        .refused = &.{
            r("JSON.parse", body("  const a = JSON.parse(\"1\");")),
            r("JSON.stringify", body("  const a = JSON.stringify(1);")),
            r("JSON.tryParse", body("  const a = JSON.tryParse(\"1\");")),
        },
        .clean = c(top("import { parseJson } from \"zttp:json\";\nfunction g(): boolean {\n  const a = parseJson(\"1\");\n  return a.ok;\n}")),
    },
    .{
        .key = "An option of `fetch` or `fetchWithRetry` that does not exist, such as `{ timeoutMs: 500 }`",
        .refused = &.{
            r("fetch", top(fetch_import ++ "function g(): number {\n  return fetch(\"https://a.test\", { qurey: { a: \"1\" } }).status;\n}")),
            r("fetchWithRetry", top(fetch_import ++ "function g(): number {\n  return fetchWithRetry(\"https://a.test\", { max_response_bytes: 8 }).status;\n}")),
            r("{ timeoutMs: 500 }", top(fetch_import ++ "function g(): number {\n  const init = { timeoutMs: 500 };\n  return fetch(\"https://a.test\", init).status;\n}")),
        },
        .clean = c(top(fetch_import ++ "function g(): number {\n  return fetch(\"https://a.test\", { method: \"POST\", headers: { \"x-a\": \"b\" }, body: \"c\", query: { d: \"e\" }, maxResponseBytes: 8 }).status;\n}")),
    },
    .{
        .key = "A route key that an earlier key of the same route table always matches first, such as `{ \"POST /:x\": b, \"POST /a\": a }`",
        .refused = &.{
            r("{ \"POST /:x\": b, \"POST /a\": a }", top(route_probe_prefix ++ "const routes = { \"POST /:x\": b, \"POST /a\": a };" ++ route_probe_suffix)),
            r("{ \"POST /:x\": b, \"POST /a\": a }", top(route_probe_prefix ++ "const routes = { \"post /a\": b, \"POST /a\": a };" ++ route_probe_suffix)),
            r("{ \"POST /:x\": b, \"POST /a\": a }", top(route_probe_prefix ++ "const routes = { \"POST /*\": b, \"POST /a\": a };" ++ route_probe_suffix)),
        },
        .clean = c(top(route_probe_prefix ++ "const routes = { \"GET /users/me\": a, \"GET /users/:id\": b };" ++ route_probe_suffix)),
    },
    // ----- U2a rows -----
    .{
        .key = "Assignment in expression position, such as `const m = (n = 2);`, `a = b = 3;`, and `(a = 2);`",
        .refused = &.{
            r("const m = (n = 2);", body("  let n = 1;\n  const m = (n = 2);")),
            r("a = b = 3;", body("  let a = 1;\n  let b = 2;\n  a = b = 3;")),
            r("(a = 2);", body("  let a = 1;\n  (a = 2);")),
        },
        .clean = c(body("  let n = 1;\n  n = 2;\n  const m = n;")),
    },
    .{
        .key = "A declaration with no initializer, such as `let a: number;` and `const a: number;`",
        .refused = &.{
            r("let a: number;", top("function g(): number {\n  let a: number;\n  a = 1;\n  return a;\n}")),
            r("const a: number;", top("function g(): number {\n  const a: number;\n  return a;\n}")),
        },
        .clean = c(top("function g(): number {\n  const a: number = 1;\n  return a;\n}")),
    },
    .{
        .key = "An `import` after a declaration",
        .refused = &.{
            r("import", top("const a = 1;\nimport { dictEmpty } from \"zttp:collections\";\nfunction g(): Dict<string, number> {\n  return dictEmpty();\n}")),
            r("import", top("const a = 1;\nimport type { X } from \"./x.ts\";")),
        },
        .clean = c(top("import { dictEmpty } from \"zttp:collections\";\nconst a = 1;\nfunction g(): Dict<string, number> {\n  return dictEmpty();\n}")),
    },
    .{
        .key = "An `import` or `export` inside a function body",
        .refused = &.{
            r("import", top("function f(): Dict<string, number> {\n  import { dictEmpty } from \"zttp:collections\";\n  return dictEmpty();\n}")),
            r("export", top("function f(): number {\n  export const q = 1;\n  return q;\n}")),
            r("import", top("function f<T>(value: string): string {import type { X } from \"./x.ts\";return value;}")),
        },
        .clean = c(top("import { dictEmpty } from \"zttp:collections\";\nexport const q: number = 1;\nfunction f(): Dict<string, number> {\n  return dictEmpty();\n}")),
    },
    .{
        .key = "A top-level statement other than a registration call with literal arguments, such as `f();`, `if (c) { f(); }`, and `schemaCompile(\"x\", text);`",
        .refused = &.{
            r("f();", top("function f(): number {\n  return 1;\n}\nf();")),
            r("if (c) { f(); }", top("const c: boolean = true;\nif (c) {\n  const y = 1;\n}")),
            r("schemaCompile(\"x\", text);", top("import { schemaCompile } from \"zttp:validate\";\nconst text: string = \"{}\";\nschemaCompile(\"x\", text);")),
        },
        .clean = c(top("import { schemaCompile as register } from \"zttp:validate\";\nregister(\"x\", \"{}\");\nregister(\"y\", \"{}\");")),
    },
    .{
        .key = "A top-level initializer with an effect, such as `const t: number = Date.now();`, `const k: string = env(\"K\") ?? \"\";`, and `const n: number = bump();` for a helper that writes module state",
        .refused = &.{
            r("const t: number = Date.now();", top("const t: number = Date.now();")),
            r("const k: string = env(\"K\") ?? \"\";", top("import { env } from \"zttp:env\";\nconst k: string = env(\"K\") ?? \"\";")),
            r("const n: number = bump();", top("const log: number[] = [];\nfunction bump(): number {\n  log.push(1);\n  return log.length;\n}\nconst n: number = bump();")),
        },
        .clean = c(top("function double(n: number): number {\n  return n * 2;\n}\nconst d: number = double(2);")),
    },
    .{
        .key = "A top-level initializer that reaches a module declaration at or after it, such as `const a: number = b;` and `const n: number = f();` for a function that reads a name that the module declares later",
        .refused = &.{
            r("const a: number = b;", top("const a: number = b;\nconst b: number = 1;")),
            r("const n: number = f();", top("function f(): number {\n  return later;\n}\nconst n: number = f();\nconst later: number = 5;")),
        },
        .clean = c(top("function isEven(n: number): boolean {\n  if (n === 0) {\n    return true;\n  }\n  return isOdd(n - 1);\n}\nfunction isOdd(n: number): boolean {\n  if (n === 0) {\n    return false;\n  }\n  return isEven(n - 1);\n}\nfunction read(): number {\n  return later;\n}\nconst later: number = 5;\nconst even: boolean = isEven(4);")),
    },
    .{
        .key = "A top-level initializer that passes a function to a call, such as `const b: number[] = xs.map((x: number): number => x * 2);` and `const b: number[] = doubled(xs);` for a helper that calls map",
        .refused = &.{
            r("const b: number[] = xs.map((x: number): number => x * 2);", top("const xs: number[] = [1, 2, 3];\nconst b: number[] = xs.map((x: number): number => x * 2);")),
            r("const b: number[] = doubled(xs);", top("function doubled(xs: number[]): number[] {\n  return xs.map((x: number): number => x * 2);\n}\nconst b: number[] = doubled([1, 2, 3]);")),
        },
        .clean = c(top("function isBig(n: number): boolean {\n  return n > 1;\n}\nconst d: number = 2;\nfunction count(): number {\n  const xs: number[] = [1, 2, 3].filter(isBig);\n  return xs.length + d;\n}")),
    },
    .{
        .key = "`import { ... } from \"zttp:types\"`",
        .refused = &.{
            r("import { ... } from \"zttp:types\"", top("import { Proof } from \"zttp:types\";")),
            r("import { ... } from \"zttp:types\"", top("import type { Proof } from \"zttp:types\";")),
        },
        .clean = c(top("function g(): Proof<number, \"deterministic\"> {\n  return 1;\n}")),
    },
    .{
        .key = "`import type X from \"./x.ts\";`",
        .refused = &.{r("import type X from \"./x.ts\";", top("import type X from \"./x.ts\";"))},
        .clean = cf(top("import type { X } from \"./x.ts\";"), &.{.{ .name = "x.ts", .text = "export type X = string;\n" }}),
    },
    .{
        .key = "A module specifier that is not a string literal, such as `import { ok } from m;` and `import type { T } from m;`",
        .refused = &.{
            r("import { ok } from m;", top("import { ok } from m;")),
            r("import type { T } from m;", top("import type { T } from m;")),
        },
        .clean = c(top("import { ok } from \"zttp:result\";")),
    },
    .{
        .key = "A `type` declaration inside a function",
        .refused = &.{r("type", top("function g(): number {\n  type L = number;\n  return 1;\n}"))},
        .clean = c(top("type L = number;\nfunction g(x: L): L {\n  return x;\n}")),
    },
    .{
        .key = "A type name that is not declared, imported, or ambient, such as `Record<K, V>`, `Map`, `Set`, `bigint`, `symbol`, `Function`, `Exclude`, `NonNullable`, `Date`, `RegExp`, `Error`, `object`, and the utility types `Partial<T>`, `Required<T>`, `Pick<T, K>`, `Omit<T, K>`, and `Readonly<T>`",
        .refused = &.{
            r("Record<K, V>", paramText("Record<string, number>")),
            r("Map", paramText("Map<string, number>")),
            r("Set", paramText("Set<number>")),
            r("bigint", paramText("bigint")),
            r("symbol", paramText("symbol")),
            r("Function", paramText("Function")),
            r("Exclude", paramText("Exclude<string, number>")),
            r("NonNullable", paramText("NonNullable<string>")),
            r("Date", paramText("Date")),
            r("RegExp", paramText("RegExp")),
            r("Error", paramText("Error")),
            r("object", paramText("object")),
            r("Partial<T>", top("type U = { id: number };\nfunction g(a: Partial<U>): number {\n  return 1;\n}")),
            r("Required<T>", top("type U = { id?: number };\nfunction g(a: Required<U>): number {\n  return 1;\n}")),
            r("Pick<T, K>", top("type U = { id: number; name: string };\nfunction g(a: Pick<U, \"id\">): number {\n  return 1;\n}")),
            r("Omit<T, K>", top("type U = { id: number; name: string };\nfunction g(a: Omit<U, \"id\">): number {\n  return 1;\n}")),
            r("Readonly<T>", top("type U = { id: number };\nfunction g(a: Readonly<U>): number {\n  return 1;\n}")),
        },
        .clean = c(top("type Item = { id: number };\ntype Partial<T> = { v: T };\nfunction g<T>(a: T, b: Item, c: readonly Item[], d: Later, e: Partial<number>): T {\n  return a;\n}\ntype Later = { v: number };")),
    },
    .{
        .key = "`FetchOptions` with no import",
        .refused = &.{r("FetchOptions", paramText("FetchOptions"))},
        .clean = c(top("import type { FetchOptions } from \"zttp:fetch\";\nfunction g(o: FetchOptions): number {\n  return 1;\n}")),
    },
    .{
        .key = "`FetchError` and `Result` with no import",
        .refused = &.{
            r("FetchError", paramText("FetchError")),
            r("Result", paramText("Result<number, string>")),
        },
        .clean = c(top("import type { FetchError } from \"zttp:fetch\";\nimport type { Result } from \"zttp:result\";\nfunction g(e: FetchError, r: Result<number, string>): number {\n  return 1;\n}")),
    },
    .{
        .key = "A `type` declaration of `Result` beside an `import type` of it",
        .refused = &.{
            r("type", top("import type { Result } from \"zttp:result\";\ntype Result<T, E> = { value: T };")),
            r("Result", top("import type { Result } from \"zttp:result\";\ntype Result<T, E> = { value: T };")),
            r("import type", top("import type { Result } from \"zttp:result\";\ntype Result<T, E> = { value: T };")),
        },
        .clean = c(top("import type { Result } from \"zttp:result\";\ntype Outcome<T, E> = { value: T };\nfunction g(r: Result<number, string>): number {\n  return 1;\n}")),
    },
    .{
        .key = "A `type` declaration of an ambient type name or of a name that an `import type` binds, such as `type Request = number;`, `type string = number;`, `type Proof<T, P> = string;`, and `type FetchOptions = number;` beside an import of it, or a generic parameter named like an ambient type, such as `function f<string>(x: number): number { return x; }`",
        .refused = &.{
            r("type", top("type Request = number;")),
            r("import type", top("import type { FetchOptions } from \"zttp:fetch\";\ntype FetchOptions = number;")),
            r("type Request = number;", top("type Request = number;")),
            r("type string = number;", top("type string = number;")),
            r("type Proof<T, P> = string;", top("type Proof<T, P> = string;")),
            r("type FetchOptions = number;", top("import type { FetchOptions } from \"zttp:fetch\";\ntype FetchOptions = number;")),
            r("function f<string>(x: number): number { return x; }", top("function f<string>(x: number): number { return x; }")),
        },
        .clean = c(top("type MyRequest = { id: string };\nfunction g(r: MyRequest): number {\n  return 1;\n}")),
    },
    .{
        .key = "A generic default, such as `function f<T = string>(a: T): T`",
        .refused = &.{
            r("function f<T = string>(a: T): T", top("function f<T = string>(a: T): T {\n  return a;\n}")),
            r("function f<T = string>(a: T): T", top("type Box<T = string> = { value: T };")),
        },
        .clean = c(top("function f<T>(a: T): T {\n  return a;\n}")),
    },
    .{
        .key = "A type-parameter modifier, such as `in`, `out`, or `const`",
        .refused = &.{
            r("in", top("function f<in T>(a: T): T {\n  return a;\n}")),
            r("out", top("function f<out T>(a: T): T {\n  return a;\n}")),
            r("const", top("function f<const T>(a: T): T {\n  return a;\n}")),
        },
        .clean = c(top("function f<T>(a: T): T {\n  return a;\n}")),
    },
    .{
        .key = "An `asserts` return type",
        .refused = &.{r("asserts", top("function f(x: unknown): asserts x is string {\n  return;\n}"))},
        .clean = c(top("function f(x: unknown): x is string {\n  return typeof x === \"string\";\n}")),
    },
    .{
        .key = "A keyof type, such as `keyof T`",
        .refused = &.{r("keyof T", top("type K<T> = keyof T;"))},
        .clean = c(top("type K = \"a\" | \"b\";")),
    },
    .{
        .key = "An indexed access type, such as `A[\"a\"]`",
        .refused = &.{r("A[\"a\"]", top("type A = { a: number };\nfunction f(x: A[\"a\"]): number {\n  return x;\n}"))},
        .clean = c(top("type A = { a: number };\nfunction f(x: number): number {\n  return x;\n}")),
    },
    .{
        .key = "An index signature, such as `{ [k: string]: number }`",
        .refused = &.{
            r("{ [k: string]: number }", top("type D = { [k: string]: number };")),
            r("{ [k: string]: number }", top("function f(x: { [k: string]: number }): number {\n  return 1;\n}")),
        },
        .clean = c(top("type D = Dict<string, number>;")),
    },
    .{
        .key = "A mapped type, such as `{ [K in \"a\" | \"b\"]: number }`",
        .refused = &.{r("{ [K in \"a\" | \"b\"]: number }", top("type M = { [K in \"a\" | \"b\"]: number };"))},
        .clean = c(top("type M = { a: number; b: number };")),
    },
    .{
        .key = "A conditional type, such as `T extends string ? number : boolean`, including one that uses infer",
        .refused = &.{r("T extends string ? number : boolean", top("type C<T> = T extends string ? number : boolean;"))},
        .clean = c(top("type C = number;")),
    },
    .{
        .key = "A type-position typeof that is not a resolved brand identity inside imported Nominal, such as `typeof base`",
        .refused = &.{r("typeof base", top("const base: number = 1;\nfunction f(x: typeof base): number {\n  return x;\n}"))},
        .clean = c(top("import type { Nominal } from \"zttp:core\";\ndeclare const idBrand: unique symbol;\ntype Id = Nominal<string, typeof idBrand>;\nfunction f(x: Id): Id {\n  return x;\n}")),
    },
    .{
        .key = "A quoted key in a record type, such as `{ \"a\": number }`",
        .refused = &.{
            r("{ \"a\": number }", top("type R = { \"a\": number };")),
            r("{ \"a\": number }", top("type R = { \"a\": number };\nfunction g(r: R): number {\n  return r.a;\n}")),
        },
        .clean = c(top("type R = { a: number };")),
    },
    .{
        .key = "A number literal type that is not an integer in -32768..32767, such as `1.5`, `1e3`, and `40000`",
        .refused = &.{
            r("1.5", paramText("string | 1.5")),
            r("1e3", paramText("string | 1e3")),
            r("40000", paramText("string | 40000")),
            r("40000", paramText("string | -32769")),
            r("40000", paramText("string | 0x8000")),
        },
        .clean = c(paramText("string | 32767 | -32768 | 0x7FFF")),
    },
    .{
        .key = "A type form outside the admitted grammar, such as `new () => T`, `unique symbol` outside the exact brand declaration, `[string?]`, `[a: string]`, `[...string[]]`, a rest parameter in a function type such as `(...a: string[]) => number`, a method signature such as `{ m(): number }`, a call signature such as `{ (): number }`, and an empty parenthesized type with no arrow, such as `Outer<()>` and `type E = ();`",
        .refused = &.{
            r("new () => T", paramText("new () => string")),
            r("unique symbol", paramText("unique symbol")),
            r("[string?]", paramText("[string?]")),
            r("[a: string]", paramText("[a: string]")),
            r("[...string[]]", paramText("[...string[]]")),
            r("(...a: string[]) => number", paramText("(...a: string[]) => number")),
            r("{ m(): number }", paramText("{ m(): number }")),
            r("{ (): number }", paramText("{ (): number }")),
            r("Outer<()>", top("type Outer<T> = { v: T };\nfunction g(a: Outer<()>): number {\n  return 1;\n}")),
            r("type E = ();", top("type E = ();")),
        },
        .clean = c(top("function g(a: [string]): number {\n  return 1;\n}")),
    },
    .{
        .key = "An unrecognized type, such as `number number`, an empty type, such as `type L = ;`, a field with no type, such as `{ x: }`, a missing separator, such as `{ x: number y: string }`, `(x: number y: string) => number`, `B<string number>`, and `[number string]`, a function type with no return type, such as `(x: number) =>`, an unclosed bracket, such as `number [`, an explicit call type argument, such as `f<number number>(1)` and `f< <number>>(1)`, a generic constraint, such as `T extends number string`, and a type parameter that is not a name with an optional constraint, such as `<1>`, `<T U>`, `<T extends>`, and `<<T>>`, and an empty type parameter or type argument list, such as `function g<>`, `B<>`, and `f<>(1)`",
        .refused = &.{
            r("number number", top("type L = number number;")),
            r("type L = ;", top("type L = ;")),
            r("{ x: }", top("type L = { x: };")),
            r("{ x: number y: string }", top("type L = { x: number y: string };")),
            r("(x: number y: string) => number", paramText("(x: number y: string) => number")),
            r("B<string number>", top("type B<T> = { v: T };\nfunction g(a: B<string number>): number {\n  return 1;\n}")),
            r("[number string]", paramText("[number string]")),
            r("(x: number) =>", paramText("(x: number) =>")),
            r("number [", paramText("number [")),
            r("f<number number>(1)", top("function f<T>(a: T): T {\n  return a;\n}\nfunction g(): number {\n  return f<number number>(1);\n}")),
            r("f< <number>>(1)", top("function f<T>(a: T): T {\n  return a;\n}\nfunction g(): number {\n  return f< <number>>(1);\n}")),
            r("T extends number string", top("function f<T extends number string>(a: T): T {\n  return a;\n}")),
            r("<1>", top("function f<1>(a: number): number {\n  return a;\n}")),
            r("<T U>", top("function f<T U>(a: T): T {\n  return a;\n}")),
            r("<T extends>", top("function f<T extends>(a: T): T {\n  return a;\n}")),
            r("<<T>>", top("function f<<T>>(a: T): T {\n  return a;\n}")),
            r("function g<>", top("function g<>(a: number): number {\n  return a;\n}")),
            r("B<>", top("type B<T> = { v: T };\nfunction g(a: B<>): number {\n  return 1;\n}")),
            r("f<>(1)", top("function f<T>(a: T): T {\n  return a;\n}\nfunction g(): number {\n  return f<>(1);\n}")),
        },
        .clean = c(top("type L = { x: number; y: string };\ntype B<T> = { v: T };\nfunction f<T extends string>(a: T): T {\n  return a;\n}\nfunction g(a: B<string>, h: (x: number, y: string) => number, t: [number, string], xs: number[]): number {\n  return f<string>(\"a\") === \"a\" ? 1 : 2;\n}\nfunction k(n: 400, m: -1, s: \"a\" | 0x10): string {\n  return f<\"a,b\">(\"a,b\");\n}\nfunction w(): string {\n  return f</* x, y */ string>(\"s\");\n}")),
    },
    .{
        .key = "A record type with comma separators, such as `{ a: number, b: string }`",
        .refused = &.{r("{ a: number, b: string }", paramText("{ a: number, b: string }"))},
        .clean = c(paramText("{ a: number; b: string }")),
    },
    .{
        .key = "`readonly` on a record type, such as `readonly { a: number }`",
        .refused = &.{
            r("readonly", paramText("readonly { a: number }")),
            r("readonly { a: number }", paramText("readonly { a: number }")),
        },
        .clean = c(paramText("{ a: number }")),
    },
    .{
        .key = "A declaration that binds two names, such as `const a = 1, b = 2;`",
        .refused = &.{r("const a = 1, b = 2;", body("  const a = 1, b = 2;"))},
        .clean = c(body("  const a = 1;\n  const b = 2;")),
    },
    .{
        .key = "A declaration of a name that an enclosing or a nested scope already declares, such as a body `const a = 2;` under the parameter `a: number`, an arrow parameter that reuses a local name such as `(v: number): number => v`, a block `const r` before a later `const r` of the function, and a local `sha256` under `import { sha256 }`",
        .refused = &.{
            r("const a = 2;", top("function g(a: number): number {\n  const a = 2;\n  return a;\n}")),
            r("a: number", top("function g(a: number): number {\n  const a = 2;\n  return a;\n}")),
            r("(v: number): number => v", body("  const v: number = 1;\n  const xs: number[] = [v];\n  const ys = xs.map((v: number): number => v);\n  assert ys.length > 0;")),
            r("const r", top("function g(c: boolean): number {\n  if (c) {\n    const r: number = 1;\n    return r;\n  }\n  const r: number = 2;\n  return r;\n}")),
            r("sha256", top("import { sha256 } from \"zttp:crypto\";\nfunction g(): number {\n  const sha256: number = 1;\n  return sha256;\n}")),
            r("import { sha256 }", top("import { sha256 } from \"zttp:crypto\";\nfunction g(): number {\n  const sha256: number = 1;\n  return sha256;\n}")),
        },
        .clean = c(top("function g(c: boolean): number {\n  if (c) {\n    const r: number = 1;\n    return r;\n  }\n  if (!c) {\n    const r: number = 2;\n    return r;\n  }\n  return 0;\n}")),
    },
    .{
        .key = "A second declaration of a name in one scope, such as `const a = 1; const a = 2;`, a `function` and a `const` of one name, and an import and a declaration of one name",
        .refused = &.{
            r("const a = 1; const a = 2;", body("  const a = 1;\n  const a = 2;")),
            r("function", top("function g(): number {\n  return 1;\n}\nconst g = 2;")),
            r("const", top("import { dictEmpty } from \"zttp:collections\";\nconst dictEmpty = 1;")),
        },
        .clean = c(body("  const a = 1;\n  const b = 2;")),
    },
    .{
        .key = "An assignment to a `const` binding, such as `const n: number = 1; n = 2;` and `for (const k of xs) { k = 1; }`",
        .refused = &.{
            r("const", top("const n: number = 1;\nfunction g(): number {\n  n = 2;\n  return n;\n}")),
            r("const n: number = 1; n = 2;", top("function g(): number {\n  const n: number = 1;\n  n = 2;\n  return n;\n}")),
            r("for (const k of xs) { k = 1; }", top("function g(xs: number[]): number {\n  for (const k of xs) {\n    k = 1;\n  }\n  return 0;\n}")),
        },
        .clean = c(top("function g(): number {\n  let n: number = 1;\n  n = 2;\n  return n;\n}")),
    },
    .{
        .key = "A declaration that holds a function value, such as `const tag = helper;`, `let tag = helper;`, and `const tag = id((x: string): string => x);`",
        .refused = &.{
            r("const tag = helper;", top("function helper(x: string): string {\n  return x;\n}\nfunction g(): string {\n  const tag = helper;\n  return tag(\"a\");\n}")),
            r("const tag = helper;", top("function helper(x: string): string {\n  return x;\n}\nconst tag = helper;\nfunction g(): string {\n  return tag(\"a\");\n}")),
            r("let tag = helper;", top("function helper(x: string): string {\n  return x;\n}\nfunction g(): string {\n  let tag = helper;\n  tag = helper;\n  return tag(\"a\");\n}")),
            r("const tag = id((x: string): string => x);", top("function id<F>(f: F): F {\n  return f;\n}\nfunction g(): string {\n  const tag = id((x: string): string => x);\n  return tag(\"a\");\n}")),
        },
        .clean = c(top("function helper(x: string): string {\n  return x;\n}\nfunction g(xs: string[]): string[] {\n  return xs.map(helper);\n}")),
    },
    .{
        .key = "A reserved word as a value name or a type name, such as `const set = 1;`, `function from(): number`, a parameter named `of`, an arrow parameter named `get`, the pattern binding `when { from }`, `import { dictEmpty as match }`, `type true = number;`, and the generic parameter in `function f<if>(x: number): number { return x; }`",
        .refused = &.{
            r("const set = 1;", body("  const set = 1;")),
            r("function from(): number", top("function from(): number {\n  return 1;\n}")),
            r("of", top("function g(of: number): number {\n  return of;\n}")),
            r("get", body("  const xs = [1, 2];\n  const ys = xs.map((get: number): number => get);\n  assert ys.length > 0;")),
            r("import { dictEmpty as match }", top("import { dictEmpty as match } from \"zttp:collections\";")),
            r("type true = number;", top("type true = number;")),
            r("function f<if>(x: number): number { return x; }", top("function f<if>(x: number): number { return x; }")),
            r("when { from }", top("type M = { kind: \"a\"; from: number } | { kind: \"b\" };\nfunction g(m: M): number {\n  return match (m) {\n    when { kind: \"a\", from }: 1\n    when { kind: \"b\" }: 0\n  };\n}")),
        },
        .clean = c(top("import { assert, match } from \"zttp:core\";\ntype M = { kind: \"a\"; from: number } | { kind: \"b\" };\nfunction g(m: M): number {\n  const x = { assert: 1, set: 2 };\n  assert(x.assert + x.set > 0);\n  return match(m).with({ kind: \"a\" }, (selected) => selected.from).with({ kind: \"b\" }, () => 0).exhaustive();\n}")),
    },
    .{
        .key = "`for...of` over a value that is not an array, a tuple, or range(n), such as a record, a number, a string, a Dict, a namespace, a function, or an array that may be null",
        .refused = &.{
            r("for...of", body("  const o = { a: 1 };\n  for (const v of o) {\n    const y = v;\n  }")),
            r("for...of", body("  for (const k of 5) {\n    const y = k;\n  }")),
            r("for...of", body("  const s = \"abc\";\n  for (const c of s) {\n    const y = c;\n  }")),
            r("for...of", top("function g(d: Dict<string, number>): number {\n  for (const e of d) {\n    const y = e;\n  }\n  return 1;\n}")),
            r("for...of", top("function g(u: unknown): number {\n  for (const e of u) {\n    const y = e;\n  }\n  return 1;\n}")),
            r("for...of", body("  for (const x of Math) {\n    const y = x;\n  }")),
            r("for...of", body("  for (const x of Object.keys) {\n    const y = x;\n  }")),
            r("for...of", top("function g(s: string[] | null): number {\n  for (const x of s) {\n    const y = x;\n  }\n  return 1;\n}")),
        },
        .clean = c(top("import { dictEntries } from \"zttp:collections\";\nfunction g(xs: number[], t: [number, string], d: Dict<string, number>, s: string): number {\n  for (const a of xs) {\n    const y = a;\n  }\n  for (const b of t) {\n    const y = b;\n  }\n  for (const i of range(3)) {\n    const y = i;\n  }\n  for (const e of dictEntries(d)) {\n    const y = e;\n  }\n  for (const ch of s.split(\"\")) {\n    const y = ch;\n  }\n  return 1;\n}")),
    },
    .{
        .key = "A `range` call with an argument count other than 1, or with an argument that is not a number",
        .refused = &.{
            r("range", body("  for (const i of range(1, 2)) {\n    const y = i;\n  }")),
            r("range", body("  for (const i of range(\"3\")) {\n    const y = i;\n  }")),
        },
        .clean = c(body("  for (const i of range(3)) {\n    const y = i;\n  }")),
    },
    .{
        .key = "C-style `for (;;)`",
        .refused = &.{r("for (;;)", body("  for (;;) {\n  }"))},
        .clean = c(body("  for (const i of range(3)) {\n    const y = i;\n  }")),
    },
    .{
        .key = "Labeled `break` and `continue`",
        .refused = &.{
            r("break", body("  outer: for (const i of range(3)) {\n    break outer;\n  }")),
            r("continue", body("  outer: for (const i of range(3)) {\n    continue outer;\n  }")),
        },
        .clean = c(body("  for (const i of range(3)) {\n    if (i === 1) {\n      break;\n    }\n  }")),
    },
    .{
        .key = "`break` or `continue` outside a loop",
        .refused = &.{
            r("break", body("  break;")),
            r("break", body("  if (true) {\n    break;\n  }")),
            r("continue", body("  continue;")),
        },
        .clean = c(body("  for (const i of range(3)) {\n    if (i === 1) {\n      continue;\n    }\n  }")),
    },
    .{
        .key = "Destructuring in a `for...of` head",
        .refused = &.{
            r("for...of", top("function g(xs: number[][]): number {\n  for (const [a, b] of xs) {\n  }\n  return 1;\n}")),
            r("for...of", top("function g(xs: { a: number }[]): number {\n  for (const { a } of xs) {\n  }\n  return 1;\n}")),
        },
        .clean = c(top("function g(xs: { a: number }[]): number {\n  for (const x of xs) {\n    const a = x.a;\n  }\n  return 1;\n}")),
    },
    .{
        .key = "An assignment target that is not a name, a member path, or an index, such as `(n) = 2;` and `o.a?.a = 1;`",
        .refused = &.{
            r("(n) = 2;", top("function g(): number {\n  let n = 1;\n  (n) = 2;\n  return n;\n}")),
            r("o.a?.a = 1;", top("function g(): number {\n  const o = { a: { a: 1 } };\n  o.a?.a = 1;\n  return 1;\n}")),
        },
        .clean = c(top("function g(): number {\n  let n = 1;\n  n = 2;\n  const o = { a: { a: 1 } };\n  o.a.a = 3;\n  return n;\n}")),
    },
    .{
        .key = "A call in an assignment target, such as `mk().n = 2` and `mk().a.n = 2`",
        .refused = &.{
            r("mk().n = 2", top("function mk(): { n: number } {\n  return { n: 1 };\n}\nfunction g(): number {\n  mk().n = 2;\n  return 1;\n}")),
            r("mk().a.n = 2", top("function mk(): { a: { n: number } } {\n  return { a: { n: 1 } };\n}\nfunction g(): number {\n  mk().a.n = 2;\n  return 1;\n}")),
        },
        .clean = c(top("function mk(): { n: number } {\n  return { n: 1 };\n}\nfunction g(): number {\n  const m = mk();\n  m.n = 2;\n  return m.n;\n}")),
    },
    .{
        .key = "An assignment target whose root is not a name, such as `[1, 2][0] = 5` and `[mk(), b][0].n = 2`",
        .refused = &.{
            r("[1, 2][0] = 5", body("  [1, 2][0] = 5;")),
            r("[mk(), b][0].n = 2", top("function mk(): { n: number } {\n  return { n: 1 };\n}\nfunction g(): number {\n  const b = { n: 0 };\n  [mk(), b][0].n = 2;\n  return b.n;\n}")),
        },
        .clean = c(top("function g(): number {\n  const xs = [1, 2];\n  xs[0] = 5;\n  return xs.length;\n}")),
    },
    .{
        .key = "A bigint literal, such as `10n`",
        .refused = &.{r("10n", body("  const a = 10n;"))},
        .clean = c(body("  const a = 10;")),
    },
    .{
        .key = "A body that is not a block, such as `if (c) g();`, `else g();`, and `for (const k of xs) g();`",
        .refused = &.{
            r("if (c) g();", top(g_fn ++ "function h(c: boolean): number {\n  if (c) g();\n  return 2;\n}")),
            r("else g();", top(g_fn ++ "function h(c: boolean): number {\n  if (c) {\n    return 1;\n  } else g();\n  return 2;\n}")),
            r("for (const k of xs) g();", top(g_fn ++ "function h(xs: number[]): number {\n  for (const k of xs) g();\n  return 2;\n}")),
        },
        .clean = c(top(g_fn ++ "function h(c: boolean, d: boolean): number {\n  if (c) {\n    g();\n  } else if (d) {\n    g();\n  } else {\n    g();\n  }\n  return 2;\n}")),
    },
};

pub const refusal_rows = refusal_rows_a ++ refusal_rows_b ++ refusal_rows_c;
